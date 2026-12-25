#ifndef FLTK_BRIDGE_H
#define FLTK_BRIDGE_H

#ifdef __cplusplus
extern "C" {
#endif

/* What FLTK reports, on the thread that pumps its events */
typedef struct {
    void (*event)(int type, int param1, int param2);  /* one of FLTK_EVT_* below */
    void (*file)(const char* path);
    void (*font)(const char* face, int size, int bold, int italic);
    void (*print)(int from_page, int to_page, int copies);
    void (*find)(const char* action, const char* find_text, const char* replace_text, int match_case, int search_down);
    void (*page_setup)(int left, int top, int right, int bottom, int paper_w, int paper_h, int orientation);
    void (*edit_text)(const char* text);
    void (*control_text)(int id, const char* text);  /* the user changed an edit control of a dialog */
} fltk_callbacks;

/* Initialization */
void fltk_init(int w, int h, const char* title, const fltk_callbacks* callbacks);
void fltk_show_window(void);
void fltk_wait(double seconds);     /* blocking event pump (Fl::wait()) */
void fltk_watch_wake_fd(int fd);    /* end fltk_wait when this eventfd is written */

/* Window chrome */
void fltk_set_title(const char* title);
void fltk_resize_window(int w, int h);

/* Framebuffer display */
void fltk_set_framebuf(const unsigned char* rgba, int w, int h);

/* Menus: list the entries in order, then show them as the menu bar or as a
 * popup. An '&' marks the underlined letter, as in Win32. */
#define FLTK_MENU_DISABLED 1
#define FLTK_MENU_CHECKED  2
#define FLTK_MENU_DIVIDER  4   /* a separator follows the entry */
void fltk_menu_item(const char* label, int id, int flags);
void fltk_menu_submenu(const char* label, int flags);
void fltk_menu_end_submenu(void);
void fltk_menu_show_bar(void);
int fltk_menu_popup(int x, int y);  /* blocks; the chosen id, or 0 when dismissed */
void fltk_enable_menu_item(int id, int enabled);
void fltk_check_menu_item(int id, int checked);

/* Dialogs */
/* Blocking message box with `n` buttons. Returns the 0-based index of the one
 * chosen: Enter runs the focused one, at first `default_index`, and Escape or
 * the close box `cancel_index`. fltk_message_box_icon() before it sets its
 * picture by the MB_ICON* bits; without the call, or with none set, it has none. */
void fltk_message_box_icon(int icon);
int fltk_message_box(const char* title, const char* text, const char* const* labels, int n,
                     int default_index, int cancel_index);

/* Modal dialog: create window, add items, then finish+show */
void fltk_show_dialog(const char* title, int cx, int cy);
void fltk_add_dialog_item(const char* cls, int id, int x, int y, int cx, int cy,
                          const char* text, unsigned style);
void fltk_finish_dialog(void);
void fltk_close_dialog(void);

/* Modeless dialog drawn in the main window: replaces its controls and size.
 * Coordinates are dialog units, as for the modal dialog. */
void fltk_begin_controls(const char* title, int cx, int cy);
void fltk_add_dialog_control(const char* cls, int id, int x, int y, int cx, int cy,
                             const char* text, unsigned style);

/* Controls (buttons, labels, status bar, progress bar) */
void fltk_add_control(const char* cls, int id, int x, int y, int w, int h,
                      unsigned style, const char* text);
void fltk_update_control_text(int id, const char* text);
void fltk_update_control_value(int id, int value);
void fltk_set_control_checked(int id, int checked);
void fltk_set_listbox_items(int id, const char* items, int count);  /* `count` bytes, one item per line */
void fltk_set_control_color(int id, unsigned color);
void fltk_open_color_dialog(unsigned initial);
void fltk_update_control_range(int id, int min, int max);

/* Clipboard + window icon */
void fltk_set_clipboard(const char* text);
void fltk_set_icon(const unsigned char* ico, int len);  /* an .ico file */

/* Host dialogs. The modal ones answer through their callback or with
 * FLTK_EVT_CANCEL; closing the find dialog is its "close" action. */
void fltk_open_file_dialog(const char* filters, int is_save);
void fltk_open_font_dialog(const char* face, int size, int bold, int italic);
void fltk_open_print_dialog(int from_page, int to_page, int min_page, int max_page, int copies);
void fltk_open_find_dialog(const char* find_text, const char* replace_text, int is_replace);
void fltk_close_find_dialog(void);
void fltk_open_page_setup_dialog(int left, int top, int right, int bottom, int paper_w, int paper_h, int orientation, const char* units);

/* Edit / RichEdit control */
void fltk_edit_show(int multiline);
void fltk_edit_resize(int x, int y, int w, int h);
void fltk_edit_set_text(const char* text);
void fltk_edit_set_sel(int start, int end);
void fltk_edit_replace_sel(const char* text);

/* Status bar panes: count <=0 clears panes; text sets one pane (part 0
 * when no panes). Mirrors the web set_statusbar_parts/text handlers. */
void fltk_statusbar_set_parts(int count);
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

#ifdef __cplusplus
}
#endif

#endif /* FLTK_BRIDGE_H */
