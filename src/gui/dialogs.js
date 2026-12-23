'use strict';
// Common-dialog builders, loaded on first use instead of with the shell:
// nothing on the first paint opens a file, font, print, page-setup, find or
// color dialog, so their bytes wait until the guest asks for one.
// app.js loads this chunk on demand (see queueDialogMessage there) and queues
// the asking message until it arrives; a failed chunk is reported in the
// status line, never a silent missing dialog. This file shares app.js's
// classic-script lexical scope (div, ws, showDialog, ...), so it must load
// as a plain script after app.js, never as a module or in isolation.
window.__zineDialogsReady = false;

function showColorDialog(msg) {
    const init = msg.initial >>> 0;
    const toHex = (v) => v.toString(16).padStart(2, '0');
    const initial = '#' + toHex((init >> 16) & 0xFF) + toHex((init >> 8) & 0xFF) + toHex(init & 0xFF);
    const colorInput = input({type: 'color', id: 'color-picker', class: 'win2k-color', value: initial,
        style: 'width:100%;'});
    const cancelColor = () => {
        if (!ws || ws.readyState !== WebSocket.OPEN) {
            reportDisconnected('The color was not chosen.');
            return false;
        }
        ws.send(JSON.stringify({type: 'color_selected', color: -1}));
        hideDialog();
        return true;
    };
    const sendColor = () => {
        const v = colorInput.value;
        const r = parseInt(v.substr(1, 2), 16), g = parseInt(v.substr(3, 2), 16), b = parseInt(v.substr(5, 2), 16);
        if (!ws || ws.readyState !== WebSocket.OPEN) {
            reportDisconnected('The color was not chosen.');
            return;
        }
        ws.send(JSON.stringify({type: 'color_selected', color: (r << 16) | (g << 8) | b}));
        hideDialog();
    };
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
    const nameErrorEl = div({class: 'dlg-error', id: 'dialog-name-error', role: 'alert', style: 'display:none;'});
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
    const backBtn = button({type: 'button', class: 'comdlg-toolbar-btn', title: 'Go To Last Folder Visited',
        'aria-label': 'Go To Last Folder Visited', onclick: () => navigateBack()}, img({src: "data:image/svg+xml;utf8,<svg viewBox='0 0 16 16' width='16' height='16' xmlns='http://www.w3.org/2000/svg' shape-rendering='crispEdges'>  <path d='M10 1L4 8l6 7v-3L7 8l3-4z' fill='%23FFFFFF' stroke='%23404040' stroke-width='1' stroke-linejoin='miter'/> <path d='M10 4L7 8l3 4v-1L8 8l2-1z' fill='%23808080'/></svg>", alt: '', width: 16, height: 16}));
    const upBtn = button({type: 'button', class: 'comdlg-toolbar-btn', title: 'Up One Level',
        'aria-label': 'Up One Level', onclick: () => navigateUp()}, img({src: "data:image/svg+xml;utf8,<svg viewBox='0 0 16 16' width='16' height='16' xmlns='http://www.w3.org/2000/svg' shape-rendering='crispEdges'>  <path d='M8 1L2 8h4v7h4V8h4z' fill='%23FFFFFF' stroke='%23404040' stroke-width='1' stroke-linejoin='miter'/> <path d='M8 4L5 8h2v5h2V8h2z' fill='%23D4D0C8'/></svg>", alt: '', width: 16, height: 16}));

    function updateLookIn() {
        // Show just the last folder name, like Windows does; the full
        // path goes on the tooltip, since two folders with one name
        // (Desktop/sub and Documents/sub) are otherwise told apart only
        // by leaving and returning.
        const parts = currentPath.split('/');
        lookInLabel.textContent = parts[parts.length - 1] || currentPath;
        lookInLabel.title = currentPath;
    }
    function updateToolbarState() {
        const canBack = pathHistory.length > 0;
        backBtn.style.opacity = canBack ? '1' : '0.5';
        backBtn.style.pointerEvents = canBack ? 'auto' : 'none';
        // A pointer-events-disabled button stays in the tab
        // order and fires on Enter/Space; disable it for real
        // so keyboard and AT see the same state (WCAG 4.1.2).
        backBtn.disabled = !canBack;
        // Disable Up when at root "Desktop"
        const atRoot = currentPath === 'Desktop';
        upBtn.style.opacity = atRoot ? '0.5' : '1';
        upBtn.style.pointerEvents = atRoot ? 'none' : 'auto';
        upBtn.disabled = atRoot;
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
        if (!ws || ws.readyState !== WebSocket.OPEN) {
            showNameError('Not connected. The file was not opened.');
            return;
        }
        fileOpenSent = true;
        ws.send(JSON.stringify({ type: 'open_file', filename: f, dir: currentPath }));
        hideDialog();
    }
    function navigateTo(newPath, record = true) {
        if (record) pathHistory.push(currentPath);
        currentPath = newPath;
        updateLookIn();
        updateToolbarState();
        updatePlaceState();
        filenameInput.value = '';
        hideNameError();
        // Show the browse in progress instead of the folder just left.
        listingPending = true;
        listFolders = [];
        listFiles = [];
        renderFileList();
        // Request listing; offline would wait forever.
        if (!ws || ws.readyState !== WebSocket.OPEN) {
            listingPending = false;
            listFolders = [];
            listFiles = [];
            renderFileList();
            reportDisconnected('The folder was not opened.');
            return;
        }
        ws.send(JSON.stringify({ type: 'browse_directory', path: newPath }));
    }
    function navigateBack() {
        if (pathHistory.length === 0) return;
        navigateTo(pathHistory.pop(), false);
    }
    function navigateUp() {
        const parts = currentPath.split('/');
        if (parts.length <= 1) return; // Already at root
        const parentPath = parts.slice(0, -1).join('/');
        navigateTo(parentPath);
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
        // Second click on selected row opens it.
        listFolders.forEach(f => {
            const item = div({
                class: 'file-item',
                role: 'option',
                tabindex: '-1',
                'aria-selected': 'false',
                dir: 'auto',
                'data-name': f,
                'data-type': 'folder',
                title: 'Select, then click again (or double-click) to open ' + f,
                onclick: () => {
                    if (selectedItemEl === item) { navigateTo(currentPath + '/' + f); return; }
                    selectFile(f);
                },
                ondblclick: () => navigateTo(currentPath + '/' + f)
            }, img({src: folderIconSrc, alt: '', width: 16, height: 16}), span({class: 'file-item-name'}, f));
            van.add(fileListEl, item);
            itemEls.set(f, item);
        });
        files.forEach(f => {
            const item = div({
                class: 'file-item',
                role: 'option',
                tabindex: '-1',
                'aria-selected': 'false',
                dir: 'auto',
                'data-name': f,
                'data-type': 'file',
                title: 'Select, then click again (or double-click) to open ' + f,
                onclick: () => {
                    if (selectedItemEl === item) { selectFile(f); openSelectedFile(); return; }
                    selectFile(f);
                },
                ondblclick: () => { selectFile(f); openSelectedFile(); }
            }, img({src: fileIconSrc, alt: '', width: 16, height: 16}), span({class: 'file-item-name'}, f));
            van.add(fileListEl, item);
            itemEls.set(f, item);
        });
    }
    ftSel.addEventListener('change', renderFileList);
    window._fileDialogUpdate = function(folders, files, path) {
        if (path !== undefined) currentPath = path;
        listingPending = false;
        listFolders = folders || [];
        listFiles = files || [];
        renderFileList();
        updateLookIn();
        updateToolbarState();
        updatePlaceState();
    };
    renderFileList();
    updateLookIn();
    updateToolbarState();
    // The guest browses drive_c/Desktop, so only that place has
    // a backing path. The other Win2K places are not listed.
    const placeItems = [];
    function makePlace(title, iconSrc, targetPath) {
        const el = button({type: 'button',
            class: 'comdlg-place-item', title: title, dir: 'auto',
            onclick: () => { if (currentPath !== targetPath) navigateTo(targetPath); }
        }, img({src: iconSrc, alt: '', width: 24, height: 24}), span(title));
        placeItems.push({el: el, path: targetPath});
        return el;
    }
    function updatePlaceState() {
        placeItems.forEach(p => {
            const here = currentPath === p.path;
            p.el.classList.toggle('active', here);
            // aria-current, not aria-pressed: a place is a navigation
            // target, and pressed belongs to a toggle the same control
            // turns on and off (WCAG 4.1.2).
            if (here) p.el.setAttribute('aria-current', 'true');
            else p.el.removeAttribute('aria-current');
        });
    }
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
                    makePlace('Desktop', "data:image/svg+xml;utf8,<svg viewBox='0 0 24 24' width='24' height='24' xmlns='http://www.w3.org/2000/svg' shape-rendering='crispEdges'>  <rect x='2' y='2' width='20' height='15' fill='%233A6EA5' stroke='%23404040' stroke-width='1'/> <rect x='3' y='3' width='18' height='11' fill='%230A246A'/> <rect x='3' y='3' width='18' height='1' fill='%232F5D8A'/> <rect x='5' y='6' width='8' height='2' fill='%238BAC0F'/> <path d='M10 17h4v2h-4z' fill='%23D4D0C8' stroke='%23404040' stroke-width='1'/> <path d='M6 20h12v1H6zM6 19h1v2H6zM17 19h1v2h-1z' fill='%23808080'/> <path d='M6 20h1v1H6zM17 20h1v1h-1z' fill='%23FFFFFF'/></svg>", 'Desktop')),
                fileListEl, fileListHint),
            div({class: 'comdlg-bottom-row'},
                label({for: 'dialog_filename'}, 'File ', u('n'), 'ame:'),
                filenameInput,
                button({class: 'win2k-button', 'data-dialog-default': '', onclick: () => {
                    // If a folder name is typed, navigate into it
                    const val = filenameInput.value.trim();
                    const folderItem = itemEls.get(val);
                    if (folderItem && folderItem.dataset.type === 'folder') {
                        navigateTo(currentPath + '/' + val);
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
    updatePlaceState();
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
    let selBold = msg.bold || false;
    let selItalic = msg.italic || false;
    function getStyleIdx() {
        if (selBold && selItalic) return 3;
        if (selBold) return 2;
        if (selItalic) return 1;
        return 0;
    }
    const fontErrorEl = div({class: 'dlg-error', id: 'font-error', role: 'alert', style: 'display:none;'}, '');
    const fontInput = input({type: 'text', class: 'win2k-edit', id: 'fontdlg-font-input', value: selFont, 'aria-describedby': 'font-error', 'aria-invalid': 'false', style: 'width:160px; min-height:24px;'});
    const styleInput = input({type: 'text', class: 'win2k-edit', id: 'fontdlg-style-input', value: styles[getStyleIdx()], 'aria-describedby': 'font-error', 'aria-invalid': 'false', style: 'width:100px; min-height:24px;'});
    const sizeInput = input({type: 'text', class: 'win2k-edit', id: 'fontdlg-size-input', value: String(selSize), inputmode: 'numeric', 'aria-describedby': 'font-error', 'aria-invalid': 'false', style: 'width:50px; min-height:24px;'});
    function showFontError(text, el) {
        fontErrorEl.textContent = text;
        fontErrorEl.style.display = 'block';
        [fontInput, styleInput, sizeInput].forEach(x => x.setAttribute('aria-invalid', x === el ? 'true' : 'false'));
        el.focus();
    }
    function hideFontError() {
        fontErrorEl.style.display = 'none';
        fontInput.setAttribute('aria-invalid', 'false');
        styleInput.setAttribute('aria-invalid', 'false');
        sizeInput.setAttribute('aria-invalid', 'false');
    }
    const previewEl = div({class: 'fontdlg-preview', role: 'img', 'aria-label': 'Font preview', style: 'min-height:60px;'}, 'AaBbYyZz');
    function updatePreview() {
        previewEl.style.fontFamily = "'" + selFont + "', sans-serif";
        previewEl.style.fontSize = Math.min(selSize, 48) + 'pt';
        previewEl.style.fontWeight = selBold ? 'bold' : 'normal';
        previewEl.style.fontStyle = selItalic ? 'italic' : 'normal';
        // The sample glyphs alone name nothing for a reader who cannot
        // see the rendering (WCAG 1.1.1); the label carries the choice.
        previewEl.setAttribute('aria-label', 'Preview in ' + selFont + (selBold ? ' Bold' : '') + (selItalic ? ' Italic' : '') + ', ' + selSize + ' point');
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
                if (!el.id) el.id = 'fontdlg-opt-' + Math.random().toString(36).slice(2, 9) + '-' + [...listEl.children].indexOf(el);
                listEl.setAttribute('aria-activedescendant', el.id);
                el.scrollIntoView({block: 'nearest'});
            }
        });
    }
    // Font list. The options carry aria-activedescendant via
    // the listbox container: keyboard focus stays on the
    // listbox and arrows move the active descendant, which
    // is the pattern the file list below uses through
    // onListKey. Enter picks the option under the descendant.
    const fontListEl = div({class: 'fontdlg-list', role: 'listbox', tabindex: '0', 'aria-label': 'Font', style: 'width:160px;'});
    const fontListKey = makeListboxKey(fontListEl, (el) => {
        const v = el.textContent;
        selFont = v;
        fontInput.value = v;
        selectListItem(fontListEl, v);
        updatePreview();
    });
    fontListEl.addEventListener('keydown', fontListKey);
    fonts.forEach(f => {
        van.add(fontListEl, div({id: 'fontdlg-font-' + f.replace(/[^A-Za-z0-9_-]/g, ''), class: 'fontdlg-list-item' + (f === selFont ? ' selected' : ''), role: 'option', tabindex: '-1', 'aria-selected': f === selFont ? 'true' : 'false', onclick: () => {
            selFont = f;
            fontInput.value = f;
            selectListItem(fontListEl, f);
            updatePreview();
        }}, f));
    });
    // Style list
    const styleListEl = div({class: 'fontdlg-list', role: 'listbox', tabindex: '0', 'aria-label': 'Font style', style: 'width:100px;'});
    const styleListKey = makeListboxKey(styleListEl, (el) => {
        const i = styles.indexOf(el.textContent);
        if (i < 0) return;
        selBold = (i === 2 || i === 3);
        selItalic = (i === 1 || i === 3);
        styleInput.value = styles[i];
        selectListItem(styleListEl, styles[i]);
        updatePreview();
    });
    styleListEl.addEventListener('keydown', styleListKey);
    styles.forEach((s, i) => {
        van.add(styleListEl, div({id: 'fontdlg-style-' + s.replace(/[^A-Za-z0-9_-]/g, ''), class: 'fontdlg-list-item' + (i === getStyleIdx() ? ' selected' : ''), role: 'option', tabindex: '-1', 'aria-selected': i === getStyleIdx() ? 'true' : 'false', onclick: () => {
            selBold = (i === 2 || i === 3);
            selItalic = (i === 1 || i === 3);
            styleInput.value = s;
            selectListItem(styleListEl, s);
            updatePreview();
        }}, s));
    });
    // Size list
    const sizeListEl = div({class: 'fontdlg-list', role: 'listbox', tabindex: '0', 'aria-label': 'Size', style: 'width:50px;'});
    const sizeListKey = makeListboxKey(sizeListEl, (el) => {
        selSize = parseInt(el.textContent) || selSize;
        sizeInput.value = String(selSize);
        selectListItem(sizeListEl, String(selSize));
        updatePreview();
    });
    sizeListEl.addEventListener('keydown', sizeListKey);
    sizes.forEach(sz => {
        van.add(sizeListEl, div({id: 'fontdlg-size-' + sz, class: 'fontdlg-list-item' + (sz === selSize ? ' selected' : ''), role: 'option', tabindex: '-1', 'aria-selected': sz === selSize ? 'true' : 'false', onclick: () => {
            selSize = sz;
            sizeInput.value = String(sz);
            selectListItem(sizeListEl, String(sz));
            updatePreview();
        }}, String(sz)));
    });
    sizeInput.addEventListener('change', () => {
        const raw = String(sizeInput.value).trim();
        const v = /^[+-]?\d+$/.test(raw) ? parseInt(raw, 10) : NaN;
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
            styleInput.value = styles[getStyleIdx()];
            showFontError('Choose a style: ' + styles.join(', ') + '. Restored ' + styles[getStyleIdx()] + '.', styleInput);
            return;
        }
        hideFontError();
        selBold = (i === 2 || i === 3);
        selItalic = (i === 1 || i === 3);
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
        const rawSize = String(sizeInput.value).trim();
        const n = /^[+-]?\d+$/.test(rawSize) ? parseInt(rawSize, 10) : NaN;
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
        selBold = (si === 2 || si === 3);
        selItalic = (si === 1 || si === 3);
        if (!ws || ws.readyState !== WebSocket.OPEN) {
            reportDisconnected('The font was not chosen.');
            return;
        }
        ws.send(JSON.stringify({ type: 'font_chosen', face: selFont, size: selSize, bold: selBold, italic: selItalic }));
        hideDialog();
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
                fieldset({style: 'border:1px solid; border-color:var(--sys-shadow) var(--sys-hilight) var(--sys-hilight) var(--sys-shadow); margin:0; padding:4px 8px; flex:1;'},
                    legend({style: 'font-size:11px; padding:0 4px;'}, 'Sample'),
                    previewEl),
                div({style: 'display:flex; flex-direction:column; gap:4px;'},
                    button({class: 'win2k-button', style: 'min-width:73px;', 'data-dialog-default': '', onclick: onOK}, 'OK'),
                    button({class: 'win2k-button', style: 'min-width:73px;', onclick: () => closeDialog()}, 'Cancel')))), true
    );
    setDialogWidth(440);
    // Scroll to initial selections. This also seeds each
    // listbox's aria-activedescendant, which must be set
    // before the dialog takes focus, not 50ms after it.
    selectListItem(fontListEl, selFont);
    selectListItem(styleListEl, styles[getStyleIdx()]);
    selectListItem(sizeListEl, String(selSize));
}

function showPrintDialog(msg) {
    let fromPage = msg.from || 1;
    let toPage = msg.to || 1;
    let copies = msg.copies || 1;
    const minPage = msg.min || 1;
    const maxPage = msg.max || 100;
    const fromInput = input({type: 'text', class: 'win2k-edit', id: 'print-from-input', value: String(fromPage), inputmode: 'numeric', 'aria-describedby': 'print-range-error', 'aria-invalid': 'false', style: 'width:50px; min-height:24px;'});
    const toInput = input({type: 'text', class: 'win2k-edit', id: 'print-to-input', value: String(toPage), inputmode: 'numeric', 'aria-describedby': 'print-range-error', 'aria-invalid': 'false', style: 'width:50px; min-height:24px;'});
    const copiesInput = input({type: 'text', class: 'win2k-edit', id: 'print-copies-input', value: String(copies), inputmode: 'numeric', 'aria-describedby': 'print-range-error', 'aria-invalid': 'false', style: 'width:50px; min-height:24px;'});
    const rangeError = div({class: 'dlg-error', id: 'print-range-error', role: 'alert', style: 'display:none;'}, 'The "To" page cannot be before the "From" page.');
    // Whole-field parse: "2x" must not print from page 2 and
    // "07" must print from 7, not parse as something else.
    // The 'change' handlers below only preview; Print
    // re-reads every field, so typing without leaving the
    // field (Enter on the default button) cannot submit
    // stale numbers the user never saw validated.
    function parseWholeInt(raw) {
        const t = String(raw).trim();
        return /^[+-]?\d+$/.test(t) ? parseInt(t, 10) : NaN;
    }
    function refreshRangeError() {
        const bad = fromPage > toPage;
        rangeError.textContent = 'The "To" page cannot be before the "From" page.';
        rangeError.style.display = bad ? 'block' : 'none';
        fromInput.setAttribute('aria-invalid', bad ? 'true' : 'false');
        toInput.setAttribute('aria-invalid', bad ? 'true' : 'false');
        if (bad) fromInput.focus();
        return bad;
    }
    function numField(el, label, fallback, lo, hi) {
        const n = parseWholeInt(el.value);
        // Out of range names the range and restores the last good value,
        // as the FLTK print twin's parse_int_field does, instead of
        // silently clamping: typing 0 or 500 for a 1..100 page range
        // used to print a different range than the screen showed.
        if (isNaN(n) || n < lo || n > hi) {
            rangeError.textContent = isNaN(n)
                ? 'Enter a number for ' + label + '.'
                : 'Enter a number from ' + lo + ' to ' + hi + ' for ' + label + '.';
            rangeError.style.display = 'block';
            el.setAttribute('aria-invalid', 'true');
            el.value = String(fallback);
            el.focus();
            return null;
        }
        el.setAttribute('aria-invalid', 'false');
        return n;
    }
    fromInput.addEventListener('change', () => { const v = numField(fromInput, 'From', fromPage, minPage, maxPage); if (v !== null) { fromPage = v; fromInput.value = String(v); refreshRangeError(); } });
    toInput.addEventListener('change', () => { const v = numField(toInput, 'To', toPage, minPage, maxPage); if (v !== null) { toPage = v; toInput.value = String(v); refreshRangeError(); } });
    copiesInput.addEventListener('change', () => { const v = numField(copiesInput, 'Copies', copies, 1, 999); if (v !== null) { copies = v; copiesInput.value = String(v); refreshRangeError(); } });
    function readPrintFields() {
        const f = numField(fromInput, 'From', fromPage, minPage, maxPage);
        if (f !== null) { fromPage = f; fromInput.value = String(f); }
        const t = numField(toInput, 'To', toPage, minPage, maxPage);
        if (t !== null) { toPage = t; toInput.value = String(t); }
        const c = numField(copiesInput, 'Copies', copies, 1, 999);
        if (c !== null) { copies = c; copiesInput.value = String(c); }
        return f !== null && t !== null && c !== null && !refreshRangeError();
    }
    showDialog('Print',
        div({class: 'fontdlg-body'},
            div({class: 'fontdlg-col-row', style: 'align-items:flex-end; gap:10px; padding:8px 0;'},
                div({class: 'fontdlg-col'}, label({for: 'print-from-input'}, 'From:'), fromInput),
                div({class: 'fontdlg-col'}, label({for: 'print-to-input'}, 'To:'), toInput),
                div({class: 'fontdlg-col'}, label({for: 'print-copies-input'}, 'Copies:'), copiesInput)),
            rangeError,
            div({style: 'display:flex; justify-content:flex-end; gap:8px; margin-top:10px;'},
                button({class: 'win2k-button', style: 'min-width:73px;', 'data-dialog-default': '', onclick: () => {
                    if (!readPrintFields()) return;
                    if (!ws || ws.readyState !== WebSocket.OPEN) {
                        reportDisconnected('The print settings were not sent.');
                        return;
                    }
                    ws.send(JSON.stringify({ type: 'print_chosen', from: fromPage, to: toPage, copies: copies }));
                    hideDialog();
                }}, 'Print'),
                button({class: 'win2k-button', style: 'min-width:73px;', onclick: () => closeDialog()}, 'Cancel'))), true
    );
    setDialogWidth(360);
}

function showPageSetupDialog(msg) {
    let left = msg.left || 1000;
    let top = msg.top || 1000;
    let right = msg.right || 1000;
    let bottom = msg.bottom || 1000;
    let paperW = msg.paperW || 8500;
    let paperH = msg.paperH || 11000;
    let orientation = msg.orientation || 0;
    const units = msg.units || '0.001 in';
    const marginError = div({class: 'dlg-error', id: 'ps-margin-error', role: 'alert', style: 'display:none;'}, '');
    // Same inline-error pattern as the Print dialog's page
    // fields: a non-number or negative margin names the
    // field and restores it, instead of silently snapping
    // back to the old value with no cue which box was wrong.
    // Whole-field parse, re-run on OK just like Print: a
    // margin typed straight into OK (Enter) never saw the
    // 'change' preview and used to submit the stale value.
    function marginField(el, label, fallback) {
        const raw = String(el.value).trim();
        const n = /^[+-]?\d+$/.test(raw) ? parseInt(raw, 10) : NaN;
        if (isNaN(n) || n < 0) {
            marginError.textContent = 'Enter a number 0 or more for ' + label + '.';
            marginError.style.display = 'block';
            el.setAttribute('aria-invalid', 'true');
            el.value = String(fallback);
            el.focus();
            return null;
        }
        el.setAttribute('aria-invalid', 'false');
        marginError.style.display = 'none';
        return n;
    }
    function readMarginFields() {
        // Sequential, not an array literal: a valid field
        // after the bad one must not hide its error again.
        const l = marginField(leftEl, 'Left', left);
        if (l === null) return false;
        const t = marginField(topEl, 'Top', top);
        if (t === null) return false;
        const r = marginField(rightEl, 'Right', right);
        if (r === null) return false;
        const b = marginField(bottomEl, 'Bottom', bottom);
        if (b === null) return false;
        left = l; top = t; right = r; bottom = b;
        leftEl.value = String(left); topEl.value = String(top);
        rightEl.value = String(right); bottomEl.value = String(bottom);
        return true;
    }
    const leftEl = input({type: 'text', inputmode: 'numeric', class: 'win2k-edit', id: 'ps-left-input', value: String(left), 'aria-describedby': 'ps-margin-error', 'aria-invalid': 'false', style: 'width:70px; min-height:24px;'});
    leftEl.addEventListener('change', () => { const v = marginField(leftEl, 'Left', left); if (v !== null) { left = v; leftEl.value = String(v); } });
    const topEl = input({type: 'text', inputmode: 'numeric', class: 'win2k-edit', id: 'ps-top-input', value: String(top), 'aria-describedby': 'ps-margin-error', 'aria-invalid': 'false', style: 'width:70px; min-height:24px;'});
    topEl.addEventListener('change', () => { const v = marginField(topEl, 'Top', top); if (v !== null) { top = v; topEl.value = String(v); } });
    const rightEl = input({type: 'text', inputmode: 'numeric', class: 'win2k-edit', id: 'ps-right-input', value: String(right), 'aria-describedby': 'ps-margin-error', 'aria-invalid': 'false', style: 'width:70px; min-height:24px;'});
    rightEl.addEventListener('change', () => { const v = marginField(rightEl, 'Right', right); if (v !== null) { right = v; rightEl.value = String(v); } });
    const bottomEl = input({type: 'text', inputmode: 'numeric', class: 'win2k-edit', id: 'ps-bottom-input', value: String(bottom), 'aria-describedby': 'ps-margin-error', 'aria-invalid': 'false', style: 'width:70px; min-height:24px;'});
    bottomEl.addEventListener('change', () => { const v = marginField(bottomEl, 'Bottom', bottom); if (v !== null) { bottom = v; bottomEl.value = String(v); } });
    // Seeded from the guest orientation: opened unchecked, a landscape setup
    // reaching OK untouched would show portrait with nothing on screen saying so.
    const landscapeChk = input({type: 'checkbox', id: 'ps-landscape', checked: !!msg.orientation, style: 'margin-right:4px;',
        onchange: (e) => { orientation = e.target.checked ? 1 : 0; }});
    showDialog('Page Setup',
        div({class: 'fontdlg-body'},
            div({style: 'font-size:11px; margin-bottom:6px;'}, 'Margins (' + units + '):'),
            div({class: 'fontdlg-col-row', style: 'align-items:flex-end; gap:10px; margin-bottom:10px;'},
                div({class: 'fontdlg-col'}, label({for: 'ps-left-input'}, 'Left:'), leftEl),
                div({class: 'fontdlg-col'}, label({for: 'ps-top-input'}, 'Top:'), topEl),
                div({class: 'fontdlg-col'}, label({for: 'ps-right-input'}, 'Right:'), rightEl),
                div({class: 'fontdlg-col'}, label({for: 'ps-bottom-input'}, 'Bottom:'), bottomEl)),
            marginError,
            div({style: 'font-size:11px; margin-bottom:6px;'}, 'Orientation:'),
            div({style: 'display:flex; align-items:center; gap:6px; margin-bottom:10px;'},
                landscapeChk, label({for: 'ps-landscape'}, 'Landscape')),
            div({style: 'display:flex; justify-content:flex-end; gap:8px;'},
                button({class: 'win2k-button', style: 'min-width:73px;', 'data-dialog-default': '', onclick: () => {
                    if (!readMarginFields()) return;
                    if (!ws || ws.readyState !== WebSocket.OPEN) {
                        reportDisconnected('The page setup was not sent.');
                        return;
                    }
                    ws.send(JSON.stringify({ type: 'page_setup_chosen',
                        left: left, top: top, right: right, bottom: bottom,
                        paperW: paperW, paperH: paperH, orientation: orientation }));
                    hideDialog();
                }}, 'OK'),
                button({class: 'win2k-button', style: 'min-width:73px;', onclick: () => closeDialog()}, 'Cancel'))), true
    );
    setDialogWidth(420);
}

function openFindDialog(msg) {
    const isReplace = msg.mode === 'replace';
    const dialogTitle = isReplace ? 'Replace' : 'Find';
    let findText = msg.findText || '';
    let replaceText = msg.replaceText || '';
    let matchCase = false;
    let searchDown = true;
    // min-height matches every other host dialog field: the
    // 20px default sat under the 24px target floor (WCAG 2.5.8).
    // win2k-edit like every sibling host-dialog field (file, font, print,
    // page setup): without it these two kept the browser's rounded,
    // unpainted well beside era bevelled buttons and labels.
    const findInput = input({type: 'text', class: 'win2k-edit', value: findText, style: 'width:100%; min-height:24px;', id: 'find-input',
        oninput: (e) => { findText = e.target.value; }});
    const replaceInput = input({type: 'text', class: 'win2k-edit', value: replaceText, style: 'width:100%; min-height:24px;', id: 'replace-input',
        oninput: (e) => { replaceText = e.target.value; }});
    const matchCaseCheck = input({type: 'checkbox', id: 'find-match-case',
        onchange: (e) => { matchCase = e.target.checked; }});
    // An empty search used to POST anyway: "Find Next" with
    // no text did nothing visible, so the user could not
    // tell an empty field from a failed search. Name it in
    // place, the way the file/print dialogs do, and keep
    // focus there so typing the text is the next action.
    const findError = div({class: 'dlg-error', id: 'find-error', role: 'alert', style: 'display:none;'}, 'Type text to find.');
    findInput.setAttribute('aria-describedby', 'find-error');
    findInput.addEventListener('input', () => {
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
        if (!ws || ws.readyState !== 1) {
            reportDisconnected('The command was not sent.');
            return false;
        }
        ws.send(JSON.stringify({
            type: 'find_action', action: action,
            findText: findText, replaceText: replaceText,
            matchCase: matchCase, searchDown: searchDown
        }));
        return true;
    }
    // The find dialog is the guest's, so closing it reports a
    // close the way its own Cancel button does.
    function closeFindDialog() {
        if (sendFindAction('close')) hideDialog();
    }
    const replaceRow = isReplace ? div({style: 'display:flex; align-items:center; gap:8px; margin-bottom:8px;'},
        label({for: 'replace-input', style: 'min-width:80px;'}, 'Replace with:'), replaceInput) : null;
    const replaceButtons = isReplace ? [
        button({class: 'win2k-button', style: 'min-width:80px;', onclick: () => sendFindAction('replace')}, 'Replace'),
        button({class: 'win2k-button', style: 'min-width:80px;', onclick: () => sendFindAction('replace_all')}, 'Replace All')
    ] : [];
    showDialog(dialogTitle,
        div({style: 'display:flex; gap:12px;'},
            div({style: 'flex:1;'},
                div({style: 'display:flex; align-items:center; gap:8px; margin-bottom:8px;'},
                    label({for: 'find-input', style: 'min-width:80px;'}, 'Find what:'), findInput),
                findError,
                replaceRow ? replaceRow : '',
                div({style: 'display:flex; align-items:center; gap:16px; margin-top:4px;'},
                    div({style: 'display:flex; align-items:center; gap:4px;'}, matchCaseCheck, label({for: 'find-match-case'}, 'Match case')),
                    !isReplace ? fieldset({style: 'border:1px solid; border-color:var(--sys-shadow) var(--sys-hilight) var(--sys-hilight) var(--sys-shadow); margin:0; padding:4px 8px;'},
                        legend({style: 'font-size:11px; padding:0 4px;'}, 'Direction'),
                        div({style: 'display:flex; gap:12px;'},
                            div({}, input({type: 'radio', name: 'find-dir', id: 'find-up',
                                onchange: () => { searchDown = false; }}), label({for: 'find-up'}, 'Up')),
                            div({}, input({type: 'radio', name: 'find-dir', id: 'find-down', checked: true,
                                onchange: () => { searchDown = true; }}), label({for: 'find-down'}, 'Down'))
                        )) : '')),
            div({style: 'display:flex; flex-direction:column; gap:4px;'},
                button({class: 'win2k-button', style: 'min-width:80px;', 'data-dialog-default': '', onclick: () => sendFindAction('find_next')}, 'Find Next'),
                ...replaceButtons,
                button({class: 'win2k-button', style: 'min-width:80px;', onclick: closeFindDialog}, 'Cancel'))), true
    );
    dialogCancel = closeFindDialog;
    setDialogWidth(isReplace ? 420 : 380);
}

window.__zineDialogsReady = true;
if (window.__zineDialogsLoaded) window.__zineDialogsLoaded();
