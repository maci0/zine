# Web UI HTTP and WebSocket protocol

The native build serves the browser UI at `http://127.0.0.1:1995` through a
read-only static file server and one live-state WebSocket endpoint.
`src/gui/web_ui.zig` handles both. `src/gui/app.js` is the reference client.

## HTTP

| Request | Response |
| --- | --- |
| `GET /` or `GET /index.html` | The UI shell |
| `GET /<asset>` | A declared asset (see below) read from `src/gui/`, or 404 for a path that is undeclared, missing, or names a directory; 413 for a declared on-disk asset over 10 MiB (`max_static_file_size` in `web_ui.zig`), and 500 when the asset path overflows the 256-byte request buffer or the file cannot be allocated, opened, or read |
| `GET /ws` with `Upgrade: websocket` | 101, then the WebSocket protocol below |
| `GET /ws` without an upgrade header | 400 |
| `GET /ws` when 8 WebSocket clients are already connected | 503 |
| Any path escaping `src/gui/` (absolute, `..`, NUL, or a percent-encoded `%2e` / `%00`) | 403 |
| Any method other than `GET` or `HEAD` on a static path | 405 with `Allow: GET, HEAD` |
| Any method other than `GET` on `/ws` | 405 with `Allow: GET` (after the origin check) |

The query string is stripped before routing, so `/ws?cache=1` reaches the
WebSocket endpoint and `/app.js?v=2` serves the asset.

`/ws` is an exact path. With the default bind address a browser handshake must
carry an `Origin` of `http://127.0.0.1:1995`, `http://localhost:1995`, or
`http://[::1]:1995`; any other origin gets 403. `ZINE_WEB_HOST` and
`ZINE_WEB_PORT` change the bind address and the allowed origin together, and
the `localhost` / `::1` aliases are accepted only for a loopback bind
address. A client that sends no `Origin` (curl, the test scripts) is allowed.

Every non-file response uses the same body: a plain-text reason with
`Content-Type: text/plain; charset=utf-8`. There is no JSON error envelope on
the HTTP side; the JSON envelope below belongs to the WebSocket side only.
The error responses that end the connection instead of answering it (an
on-disk asset that is missing, not a regular file, over the size cap, or
unreadable, and an unembedded digested asset) close the socket after the
body is sent, so a keep-alive client must reconnect for the next request.

### Static asset responses

`Content-Type` comes from the extension: `.html`, `.css`, `.js`, `.json`,
`.svg`, `.png`, `.ico`, `.wav`. Anything else is served as
`application/octet-stream`.

Assets carrying a build-time gzip variant (see `precompressedContent` in
`web_ui.zig`) are served compressed when the client's `Accept-Encoding`
negotiates gzip. `Vary: Accept-Encoding` is always sent, and the ETag covers
the representation actually sent, so a client that revalidates with
`If-None-Match` gets a 304 only for the encoding it asked for. A 304 repeats
`ETag`, `Cache-Control`, `Vary`, the security headers below (including
`Content-Security-Policy`), and `Content-Encoding: gzip` when the revalidated
representation was compressed.

The document and the assets the document names are embedded in the build and
served by digest: `/win2k-<64 hex>.css`, `/app-<64 hex>.js`,
`/dialogs-<64 hex>.js`, `/dialogs-<64 hex>.css`, `/controls-<64 hex>.css`,
`/watchdog-<64 hex>.js`, `/van.min-<64 hex>.js`, `/assets/favicon-<64 hex>.svg`,
`/assets/og-<64 hex>.png`. Those bytes cannot change under one URL, so they
answer `Cache-Control: public, max-age=31536000, immutable` and are never
revalidated. A name whose digest no build produced, or one that names different
bytes, is a 404 rather than a 200 that would pin them in a cache entry the
client was told never to revalidate. The document itself cannot carry a
digest, because it is what names the others, so it answers
`Cache-Control: private, no-cache`
and is revalidated on every load, so an edited asset is picked up on the next
one. A declared asset requested by its plain name (`/app.js`) is served from
the build, negotiating the same gzip variant, when the file under `src/gui/`
on disk is byte-identical to the embedded copy; otherwise it is read from
disk, under the same revalidating policy. Only the declared
assets (`web_asset_paths.zig`, the same list the build embeds) are served
that way: `src/gui/` also holds the server's own source, and an undeclared
path is a 404 even when a file under that name exists on disk.

Every asset response, including a 304, carries `X-Content-Type-Options:
nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer`, and a
`Content-Security-Policy` of
`default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self' <ws-url>; object-src 'none'; base-uri 'none'; frame-ancestors 'none'`.

Assets read from disk over 10 MiB are refused with 413. The build-embedded
assets (the HTML shell and the digested, precompressed files) are served
without that check.

## WebSocket messages

One JSON object per text message, discriminated by a string `type`. The server
pushes three kinds of frame:

- Binary, `width * height * 4` bytes of BGRA: one screen frame.
- Binary, 4-byte `AUD\0` prefix then PCM: one audio buffer.
- Text, JSON: window chrome and state.

On connect the server replays its cached state (resolution, window icon,
desktop icons, window position, menu, title, dialog, color dialog, controls,
the last state of each control and menu item, edit control and its text, audio
format) so a reconnecting
client is immediately consistent. Both sides may then send text messages at
any time.

### Server to client

| `type` | Payload |
| --- | --- |
| `set_resolution` | `width`, `height` |
| `menu` | `menu` |
| `check_menu_item`, `enable_menu_item` | `id`, `checked` / `enabled` |
| `set_title` | `title` |
| `set_window_pos` | `cx`, `cy` (window origin), `clientW`, `clientH` (client area) |
| `set_statusbar_text` carries `part` and `text`; `set_statusbar_parts` carries only `count` |
| `set_clipboard` | `text` |
| `set_volume` | `volume` (0-100) |
| `audio_format` | `sampleRate`, `channels`, `bitsPerSample` |
| `directory_listing` | answer to `browse_directory`: `path` (the path asked for), `folders` and `files` (arrays of names) |
| `desktop_icons` | desktop listing: `items`, an array of `name`, `is_dir`, `ext`, optional `icon` |
| `set_icon` | `base64` (the window icon image, for titlebar, taskbar, and favicon) |
| `open_file_dialog` | initial Desktop listing (`folders`, `files`, `path`), optional `mode` (`"save"`), optional `filters` |
| `open_find_dialog` | `mode` (`"find"` or `"replace"`), `findText`, `replaceText` |
| `open_font_dialog` | `face`, `size`, `bold`, `italic` |
| `show_page_setup_dialog` | `left`, `top`, `right`, `bottom`, `paperW`, `paperH`, `orientation`, `units` |
| `show_print_dialog` | `from`, `to`, `min`, `max`, `copies` |
| `show_color_dialog` | `initial` (0xRRGGBB) |
| `show_context_menu` | `x`, `y`, `items` |
| `message_box` | `title`, `text`; typed boxes add `buttons` (array of `id`, `label`), `default`, `cancel` |
| `show_controls`, `add_control`, `set_control_checked`, `set_control_color`, `set_control_limit` (`limit` in characters), `set_control_selection` (`index`, -1 for none), `set_listbox_items`, `update_control_range`, `update_control_text`, `update_control_value` | guest control state |
| `show_edit_control`, `set_edit_text`, `resize_edit_control`, `edit_setsel` (`start`, `end` in UTF-16 units), `edit_replacesel` | guest edit control state |
| `custom_dialog`, `close_dialog`, `close_find_dialog` | dialog lifecycle (`custom_dialog` carries the parsed dialog object: `title`, `cx`, `cy`, `items`; `close_find_dialog` closes only the find/replace dialog) |
| `error` | `message`: see below |

The common-dialog requests (`open_file_dialog`, `open_font_dialog`,
`show_print_dialog`, `show_page_setup_dialog`, `open_find_dialog`,
`show_color_dialog`) are handled by `dialogs.js`, which the client loads
on the first such message and caches under its digested URL. A dialog
message arriving while the chunk is in flight is queued and replayed in
order once it lands; a chunk that fails to load is reported in the
status line and the queued message is dropped. `directory_listing`
answers stay in the core script and are dropped when no file dialog is
open.

### Client to server

A message the server cannot act on is answered with
`{"type":"error","message":"..."}` and otherwise ignored. That covers a binary
frame, malformed JSON, a body that is not an object, a missing or non-string
`type`, an unknown `type`, and a required field that is missing, of the wrong
JSON type, or out of range. An optional field that is absent takes its
documented default. A present optional field of the wrong JSON type is
refused with the same envelope rather than answered with the default, because
the default would act on a value the client never sent: that covers
`replaceText` on `find_action`, `dir` on `open_file`, `x` and `y` on `wheel`,
and `sizeType` on `resize`, as it already did `button` on
`mousedown`/`mouseup`, `copies` on `print_chosen`, the style flags on
`font_chosen`, and the optional fields on `page_setup_chosen`. The connection
stays open either way. One exception: a frame larger
than the 66560-byte frame limit (`max_ws_message_len` in `web_ui.zig`,
the 65536-byte `max_sync_text_len` payload plus a 1024-byte JSON envelope)
is answered with the same envelope and then
ends the connection, because its bytes were never read and the stream cannot
be resynchronized behind it.

| `type` | Fields |
| --- | --- |
| `command` | `id` (integer, required, u32 range) |
| `keydown`, `keyup` | `key` (string, required; a `KeyboardEvent.code` with no Win32 equivalent is ignored, not an error) |
| `mousedown`, `mouseup`, `mousemove` | `x`, `y` (integers, required), `button` (integer, default 0 when absent; on `mousedown`/`mouseup` a present non-integer or out-of-range value is refused rather than delivered as the primary button, only 0 and 2 reach the guest, and any other integer button is dropped rather than delivered as the primary button; `mousemove` is always delivered as `WM_MOUSEMOVE` regardless of `button`) |
| `wheel` | `delta` (integer, required), `x`, `y` (integers, default 0; the pointer position the guest's `WM_MOUSEWHEEL` needs) |
| `resize` | `clientW`, `clientH` (integers, required, both positive), `sizeType` (integer, default 0, negatives clamped to 0, refused with an `error` frame when it does not fit the host's `usize`) |
| `close` | none |
| `open_file` | `filename` (string, required), `dir` (string, default `Desktop`) |
| `browse_directory` | `path` (string, required) |
| `launch` | `path` (string, required) |
| `find_action` | `action` (string, required: `find_next`, `replace`, `replace_all`, or `close`), `findText` (string, required), `replaceText` (string, default `""`), `matchCase` (bool, default false), `searchDown` (bool, default true) |
| `font_chosen` | `face` (string, required), `size` (integer, required, positive), `bold`, `italic` (bools, default false) |
| `print_chosen` | `from`, `to` (integers, required, both positive), `copies` (integer, default 1 when absent, positive; a present non-integer or out-of-range value is refused) |
| `page_setup_chosen` | `left`, `top` (integers, required), `right`, `bottom`, `paperW`, `paperH`, `orientation` (integers, default 0/0/8500/11000/0; an integer too large for a 32-bit field is refused instead of answered with the default, `paperW` and `paperH` must be positive, and `orientation` must be 0 or 1) |
| `color_selected` | `color` (integer, required; `0x000000` to `0xFFFFFF`, a negative value means cancel) |
| `message_box_select` | `id` (integer, required, i32 range) |
| `listbox_select` | `id` (integer, required, u32 range), `index` (integer, required, i32 range; a value outside either range is refused with an `error` frame) |
| `control_text` | `id` (integer, required, u32 range), `text` (string, required, at most 65536 bytes, of which an edit control keeps 512); the whole text of a dialog's edit control after each change by the user |
| `context_menu_select` | `id` (integer, required, u32 range; 0 dismisses the menu) |
| `cancel_dialog` | none |
| `text_sync` | `text` (string, required, at most 65536 bytes); the guest reads each line end as CR LF |
| `clipboard_sync` | `text` (string, required, at most 65536 bytes) |
| `set_volume` | `volume` (integer percent, clamped to 0-100) |

### Clipboard

`clipboard_sync` writes the shared clipboard buffer and is announced to every
connected client as `set_clipboard`, so the sending client sees its own text
come back like anyone else's.

### Paths

`open_file`, `launch`, and `browse_directory` all resolve inside the virtual
`drive_c/`. A path that is absolute, drive-qualified, carries a backslash or a
NUL, names a `.`/`..` component, or names more components than the resolver's
stack capacity holds is refused outright: `open_file` and `launch` answer
`{"type":"error"}`, and `browse_directory` answers with a `directory_listing`
message whose `folders`/`files` lists are empty, because
`renderer.listDirectory` (`buildDirectoryListing`) resolves the path the
same way and yields an empty listing for anything the resolver refuses.

A `launch` reaches `renderer.on_file_uploaded`, which only the guest's open
common file dialog installs. A launch with no such handler answers
`{"type":"error","message":"Zine runs one program at a time, ..."}` so the
client can say why the click did nothing. `open_file` reaches the same
handler and answers with the same error when no dialog is waiting for a file,
instead of dropping the choice silently.
