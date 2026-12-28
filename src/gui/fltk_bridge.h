#ifndef FLTK_BRIDGE_H
#define FLTK_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* What FLTK reports, on the thread that pumps its events */
typedef struct {
    void (*event)(int type, int param1, int param2);  /* one of FLTK_EVT_* below */
    /* The file dialog: a Win32 path, the number of the file type from 1, "Open as read-only". */
    void (*file)(const char* path, int filter, int read_only);
    /* Of that dialog, with Win32 paths; the empty folder is My Computer. Calls fltk_add_file for
       each entry of a folder, folders first; false when it cannot be read. */
    int (*list_folder)(const char* folder, const char* patterns);
    /* Writes the full path of a typed name to `path`, of FLTK_PATH_SIZE; FLTK_FILE_*. */
    int (*find_file)(const char* folder, const char* typed, char* path);
    /* Renames an entry or, with an empty old name, makes a folder; false when it fails. */
    int (*put_file)(const char* folder, const char* old_name, const char* name);
    void (*font)(const char* face, int size, int bold, int italic);
    void (*print)(int from_page, int to_page, int copies);
    void (*find)(const char* action, const char* find_text, const char* replace_text, int match_case, int search_down);
    void (*page_setup)(int left, int top, int right, int bottom, int paper_w, int paper_h, int orientation);
    void (*edit_text)(const char* text);
    void (*control_text)(int id, const char* text);  /* the user changed an edit control of a dialog */
    void (*clipboard)(const char* text);  /* what fltk_read_clipboard asked for */
} fltk_callbacks;

/* Initialization */
void fltk_init(int w, int h, const char* title, const fltk_callbacks* callbacks);
/* The width of each Latin-1 character in the font of the UI, in 1/64 pixel. */
void fltk_char_widths(unsigned short widths[256]);
/* The characters 32 to 255 of CP1252 in a font, 16 in a row, each in a cell of
 * cell_width by ascent + descent bytes with the coverage of the pixels. */
typedef struct {
    int ascent, descent, average_width, widest, cell_width;
    int indent;                    /* where a character starts in its cell */
    unsigned short advances[256];  /* 0 below 32 */
    const unsigned char* coverage; /* never freed */
} fltk_font_sheet;
/* `height` as in a LOGFONT. False when the sheet cannot be drawn. */
int fltk_draw_font(const char* face, int height, int bold, int italic, int fixed_pitch, fltk_font_sheet* sheet);
void fltk_show_window(int visible);
/* The caret of the guest on its framebuffer; none with a height of 0. */
void fltk_set_caret(int x, int y, int w, int h);  /* hidden until the first call */
void fltk_wait(double seconds);     /* blocking event pump (Fl::wait()) */
void fltk_watch_wake_fd(int fd);    /* end fltk_wait when this eventfd is written */

/* Window chrome */
void fltk_set_title(const char* title);
void fltk_resize_window(int w, int h);
/* Room beside and below the client area for the scroll bars of the window. */
void fltk_set_window_margins(int beside, int below);

/* Framebuffer display */
void fltk_set_framebuf(const unsigned char* rgba, int w, int h);

/* Menus: list the entries in order, then show them as the menu bar or as a
 * popup. An '&' marks the underlined letter, as in Win32. */
#define FLTK_MENU_DISABLED 1
#define FLTK_MENU_CHECKED  2
#define FLTK_MENU_DIVIDER  4   /* a separator follows the entry */
#define FLTK_MENU_RADIO    8   /* checked, it has a bullet */
#define FLTK_MENU_DEFAULT  16  /* in bold */
void fltk_menu_item(const char* label, int id, int flags);
void fltk_menu_submenu(const char* label, int flags);
void fltk_menu_end_submenu(void);
void fltk_menu_show_bar(int in_dialog);  /* over the guest dialog in front, else over the main window */
/* Blocks; the chosen id, or 0 when dismissed. `alignment` has the bits of TPM_CENTERALIGN,
 * TPM_RIGHTALIGN, TPM_VCENTERALIGN and TPM_BOTTOMALIGN. */
int fltk_menu_popup(int x, int y, int alignment);
void fltk_enable_menu_item(int id, int enabled);
void fltk_check_menu_item(int id, int checked, int radio);

/* Dialogs */
/* Blocking message box with `n` buttons. Returns the 0-based index of the one
 * chosen: Enter runs the focused one, at first `default_index`, and Escape or
 * the close box `cancel_index`. fltk_message_box_icon() before it sets its
 * picture by the MB_ICON* bits; without the call, or with none set, it has none. */
void fltk_message_box_icon(int icon);
int fltk_message_box(const char* title, const char* text, const char* const* labels, int n,
                     int default_index, int cancel_index);

/* Modal dialog: create window, add items, then finish+show. `behind` dialogs stay
   on the screen under it; one that was there in its place goes. */
void fltk_show_dialog(const char* title, int cx, int cy, int behind);
void fltk_add_dialog_item(const char* cls, int id, int x, int y, int cx, int cy,
                          const char* text, unsigned style, unsigned exstyle);
void fltk_finish_dialog(void);
void fltk_size_dialog(int w, int h);  /* of the client area, as fltk_resize_window */
void fltk_close_dialog(int left);  /* the one in front; at most `left` stay */

/* Modeless dialog drawn in the main window: replaces its controls and size.
 * Coordinates are dialog units, as for the modal dialog. */
void fltk_begin_controls(const char* title, int cx, int cy);
void fltk_add_dialog_control(const char* cls, int id, int x, int y, int cx, int cy,
                             const char* text, unsigned style, unsigned exstyle);

/* Controls (buttons, labels, status bar, progress bar) */
void fltk_add_control(int in_dialog, const char* cls, int id, int x, int y, int w, int h,
                      unsigned style, unsigned exstyle, const char* text);  /* else in the main window */
void fltk_place_control(int id, int x, int y, int w, int h, int visible);
void fltk_remove_control(int id);
/* Follows a changed window style: which button is the default one, and whether a scroll
   bar is a size grip. */
void fltk_set_control_style(int id, unsigned style);
/* The range, page and position of a scroll bar. It stands there whatever the user does,
   but for the thumb while they hold it. */
void fltk_set_scroll(int id, int min, int max, int page, int pos, int disabled);
/* How far the keys and a click beside the thumb move a trackbar, a page of 0 for a fifth
   of its range, and the positions from tick to tick. */
void fltk_set_track_steps(int id, int line, int page, int ticks);
/* The control an up-down control counts in. Its arrows share the edge of that, and work
   by its arrow keys. */
void fltk_set_spin_buddy(int id, int buddy);
/* What an owner-drawn button (at rest, pressed, with the focus) or static looks like, or
 * the picture on a push button (as it is, disabled; the last column and row are free):
 * `len` bytes of RGB, w * h * 3 for each look, and the text over them, a line
 * "look x y w h COLORREF text" for each run. No looks give the button its label back. */
void fltk_set_control_pictures(int id, int w, int h, const unsigned char* rgb, int len, const char* text);
/* Shows BGRA pixels over the menu bar of the main window, from its corner. */
void fltk_set_menu_picture(int w, int h, const unsigned char* bgra, int len);
/* The cursor over what the guest draws, see setCursor in renderer.zig. */
void fltk_set_cursor(int id, const unsigned char* rgba, int len, int w, int h, int hot_x, int hot_y);
/* See setMenuButtons in renderer.zig: `rgba` is 16 by 16 pixels, or empty for no icon. */
void fltk_set_menu_buttons(int shown, const unsigned char* rgba, int len, int can_close, int can_minimize);
/* See setLayers in renderer.zig: `count` numbers as the bytes of an int each. */
void fltk_set_layers(const unsigned char* numbers, int count);
void fltk_set_control_selection(int id, int index);  /* row, tab or entry; -1 for none */
void fltk_update_control_text(int id, const char* text);
/* See showDate in renderer.zig. */
void fltk_set_date(int id, const char* day, const char* clock, int none, const char* format);
void fltk_update_control_value(int id, int value);  /* of a combo box with pictures: the one beside its text */
void fltk_set_control_checked(int id, int checked);
void fltk_enable_control(int id, int enabled);
/* Gives a control the keyboard, a field with its text selected if `select`; id 0 is the window itself. */
void fltk_focus_control(int id, int select);
void fltk_select_control_text(int id, int start, int end); /* bytes in a field */
void fltk_set_control_limit(int id, int limit); /* of what the user types */
/* A font by what a LOGFONT says of it: a negative height is that of the letters. */
void fltk_set_control_font(int id, const char* face, int height, int bold, int italic, int fixed_pitch, int underline, int strike_out);
/* `count` bytes, one item per line. `shapes` has a RowShape of renderer.zig for each of
 * the `rows` items of a tree or of a list with pictures. `selected`, `keep` and
 * `reveal` are its RowsView. */
void fltk_set_listbox_items(int id, const char* items, int count, const unsigned char* shapes, int rows, int selected, int keep, int reveal);
/* RGBA images of one size, for the rows set after it. `states` are those of their states. */
void fltk_set_list_pictures(int id, int states, int w, int h, const unsigned char* rgba, int len);
/* Scrolls a list or tree to an item. */
/* See setTabs in renderer.zig: `count` tabs of four ints each. */
void fltk_set_tabs(int id, const char* texts, const unsigned char* shapes, int count, int selected, int tab_height, int height);
void fltk_reveal_row(int id, int index);
/* The `count` buttons of a toolbar, see Toolbar in renderer.zig: four ints for each, and a
 * w by h RGBA picture. The last of the ints has these flags. */
#define FLTK_TOOL_SEPARATOR 1
#define FLTK_TOOL_DISABLED  2
#define FLTK_TOOL_CHECKED   4
#define FLTK_TOOL_ARROW     8
#define FLTK_TOOL_SPLIT     16 /* the arrow is a part of its own, 13 pixels wide */
#define FLTK_TOOL_DROPS     32 /* reported when it goes down */
#define FLTK_TOOL_NO_PICTURE 64
typedef struct {
    int item_h, w, h;
    const unsigned char *pictures, *buttons;
    int count;
    const char* texts;
    int flat, beside;
} fltk_toolbar;
void fltk_set_toolbar(int id, const fltk_toolbar* bar);
/* A tip at the pointer, while that stays in a part of the front window's client area. */
void fltk_show_tip(int x, int y, int w, int h, const char* text);
/* The columns of a list view: `len` bytes of names, one per line, and two ints
 * for each of the `count`, its width and its LVCFMT_* alignment. The items have a
 * tab between columns. `looks`: 1 marks a selected row in every column, 2 rules lines. */
void fltk_set_list_columns(int id, const char* names, int len, const unsigned char* shape, int count, int looks);
/* ground: 0 the usual one, 1 none, 2 `color`. A `text` of 0 is the usual color. */
void fltk_set_control_colors(int id, int ground, unsigned color, unsigned text);
void fltk_open_color_dialog(unsigned initial);
void fltk_update_control_range(int id, int min, int max);

/* Clipboard + window icon */
void fltk_set_clipboard(const char* text);
void fltk_read_clipboard(void); /* the callback `clipboard` gets the text, if there is one */
void fltk_set_icon(const unsigned char* ico, int len);  /* an .ico file */

/* Host dialogs. The modal ones answer through their callback or with
 * FLTK_EVT_CANCEL; closing the find dialog is its "close" action. */
#define FLTK_PATH_SIZE 1024
enum { FLTK_FILE_MISSING, FLTK_FILE_NO_FOLDER, FLTK_FILE_FILE, FLTK_FILE_FOLDER };
typedef struct {
    const char *title, *folder, *name, *extension; /* "" for the usual title */
    const char* filters; /* names and patterns in turn, each with a NUL; an empty name ends them */
    int filter;          /* the chosen pair, from 1 */
    unsigned flags;      /* OFN_* */
    int is_save;
} fltk_file_dialog;
typedef struct {
    const char *name, *path, *type; /* `path` is empty except for a drive */
    int icon, is_folder;
    uint64_t size;
    int64_t modified; /* seconds since 1970 */
} fltk_file_entry;
/* The system image list: RGBA pixels of 16 and of 32 pixels, never freed. */
void fltk_set_file_icons(const unsigned char* small, const unsigned char* large);
void fltk_open_file_dialog(const fltk_file_dialog* request);

/* A tree of folders to choose one of; the answer comes as that of the file dialog. */
typedef struct {
    const char* text;   /* over the tree */
    const char* root;   /* where the tree starts; "" is Desktop, a backslash My Computer */
    const char* folder; /* the one that is selected first; "" is the root */
    int on_disk;        /* My Computer will not do */
} fltk_folder_dialog;
void fltk_open_folder_dialog(const fltk_folder_dialog* request);

void fltk_add_file(const fltk_file_entry* entry);
void fltk_open_font_dialog(const char* face, int size, int bold, int italic);
void fltk_open_print_dialog(int from_page, int to_page, int min_page, int max_page, int copies);
void fltk_open_find_dialog(const char* find_text, const char* replace_text, int is_replace);
void fltk_close_find_dialog(void);
void fltk_open_page_setup_dialog(int left, int top, int right, int bottom, int paper_w, int paper_h, int orientation, const char* units);

/* Edit / RichEdit control */
void fltk_edit_show(unsigned style, int rich); /* the window style of the guest's control */
void fltk_edit_resize(int x, int y, int w, int h);
void fltk_edit_set_text(const char* text);
void fltk_edit_focus(void);
void fltk_edit_font(const char* face, int height, int bold, int italic, int fixed_pitch);
void fltk_edit_set_sel(int start, int end);
void fltk_edit_replace_sel(const char* text);
/* An EditCommand of renderer.zig for the control of a dialog, or for the text editor with id 0. */
void fltk_edit_command(int id, int command);

/* Status bar panes: count <=0 clears panes; text sets one pane (part 0
 * when no panes). Mirrors the web set_statusbar_parts/text handlers. */
void fltk_statusbar_set_parts(int count);
/* The right edge of each pane, an int, -1 for that of the bar. Without them all
 * but the last are equally wide. */
void fltk_statusbar_set_edges(const unsigned char* edges, int count);
void fltk_statusbar_set_text(int part, const char* text);

/* Threading */
void fltk_lock(void);
void fltk_unlock(void);

/* Event types passed to the callback */
#define FLTK_EVT_KEY_DOWN     1
#define FLTK_EVT_KEY_UP       2
#define FLTK_EVT_CLOSE        3
#define FLTK_EVT_RESIZE       4
#define FLTK_EVT_MENU_CMD     5
#define FLTK_EVT_LDOWN        6
#define FLTK_EVT_LUP          7
#define FLTK_EVT_MDOWN        8   /* middle and right follow left in steps of 2 */
#define FLTK_EVT_MUP          9
#define FLTK_EVT_RDOWN        10
#define FLTK_EVT_RUP          11
#define FLTK_EVT_MOVE         12
#define FLTK_EVT_WHEEL        13
#define FLTK_EVT_COLOR_SEL    14
#define FLTK_EVT_CANCEL       15  /* a host dialog was dismissed */
#define FLTK_EVT_SELECT       16  /* control id, and the row, tab or entry chosen */
#define FLTK_EVT_COLUMN_CLICK 17  /* control id, and the column whose header was clicked */
#define FLTK_EVT_COLUMN_WIDTH 18  /* control id, and column << 16 | width */
#define FLTK_EVT_EDIT_SELECT  19  /* start and end of the user's selection in the text editor, in bytes */
#define FLTK_EVT_BRANCH       21  /* control id, and item << 1 | open: a branch of a tree opened or closed */
#define FLTK_EVT_ROW_OPEN     22  /* control id: a double click on a row of a list or tree */
#define FLTK_EVT_CONTEXT      23  /* control id, and y << 16 | x in the client area: a right click; -1: the menu key */
#define FLTK_EVT_TOOL         24  /* control id, and button << 1 | arrow: a button of a toolbar */
#define FLTK_EVT_REST         25  /* control id or 0, and y << 16 | x in the client area: the pointer rests there */
#define FLTK_EVT_CLICK        27  /* control id of a button, a label, a list view or a tree */
#define FLTK_EVT_COMBO        28  /* control id, and a ComboAct of renderer.zig */
#define FLTK_EVT_ROW_CHECK    26  /* control id, and the item whose check box was clicked */
#define FLTK_EVT_ROW_SELECT   29  /* control id, and item << 1 | selected: before FLTK_EVT_SELECT, in a list that takes several */
#define FLTK_EVT_FOCUS        30  /* control id: the user went to it */
#define FLTK_EVT_ROW_HIT      31  /* control id, and item + 1 << 8 | column: a button goes down on a list view or a tree */
#define FLTK_EVT_MENU_BUTTON  41  /* the SC_* command of a button from fltk_set_menu_buttons */
#define FLTK_EVT_SCROLL       32  /* and the SB_* code added: control id, and the position of the thumb */
#define FLTK_EVT_CLIPBOARD    42  /* whether the clipboard of the host has text, after each change */
#define FLTK_EVT_MENU_OPEN    20  /* the menu bar opens when the callback returns, with what it changed */

#ifdef __cplusplus
}
#endif

#endif /* FLTK_BRIDGE_H */
