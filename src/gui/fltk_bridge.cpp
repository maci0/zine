/*
 * C-callable FLTK 1.4 bridge for fltk_ui.zig. Covers windows, framebuffer
 * blits, the menu bar, dialogs, and threading.
 */

#include <FL/Fl.H>
#include <FL/Fl_Double_Window.H>
#include <FL/Fl_Box.H>
#include <FL/Fl_Button.H>
#include <FL/Fl_Input.H>
#include <FL/Fl_Menu_Bar.H>
#include <FL/Fl_RGB_Image.H>
#include <FL/Fl_Pack.H>
#include <FL/Fl_Scroll.H>
#include <FL/fl_ask.H>
#include <cstring>
#include <cstdlib>
#include <cstdio>
#include <cstdint>
#include <unistd.h>

#include "fltk_bridge.h"

/* ───────────────────────────────────────────────── globals */

static Fl_Double_Window* g_window  = nullptr;
static Fl_Menu_Bar*      g_menubar = nullptr;
static Fl_Box*           g_canvas  = nullptr;
static Fl_RGB_Image*     g_image   = nullptr;
static unsigned char*    g_imgbuf  = nullptr;   /* owned copy of BGRA pixels */
static int               g_img_w   = 0;
static int               g_img_h   = 0;

static fltk_event_cb     g_event_cb = nullptr;

/* Guest-control registry (filled by register_ctrl far below): the
   window's key guard reads it, so the storage stays declared here
   and the entry type rides with its owner. */
struct CtrlEntry { int id; Fl_Widget* widget; char cls[64]; };
static CtrlEntry g_ctrls[128];
static int g_ctrl_count = 0;

/* Zine's own mark (--zine-accent in win2k.css, #8BAC0F in the icons): the
 * green bar worn by host chrome only. Era surfaces keep the sys tokens.
 * The bridge darkens the brand green to #446104, the same value as
 * --zine-accent, so the slab clears 3:1 on the face (WCAG 1.4.11);
 * the brand value itself stays in the icons. fl_rgb_color() is not a
 * constant expression, so each token is spelled once here as a
 * function instead of as globals. */
static Fl_Color zine_accent(void) { return fl_rgb_color(0x44, 0x61, 0x04); }
static Fl_Color sys_face(void) { return fl_rgb_color(0xD4, 0xD0, 0xC8); }
static Fl_Color sys_sel(void) { return fl_rgb_color(0x0A, 0x24, 0x6A); }
static Fl_Color sys_error(void) { return fl_rgb_color(0x9E, 0x00, 0x00); }

/* The era UI face (--font-ui's first cross-platform entry: MS Sans Serif /
 * Tahoma on Windows, Helvetica/Arial elsewhere) at the era UI size (11px
 * at 96 DPI, the same size the web theme and the message-box probe use).
 * FLTK defaults every widget to its own Helvetica size 14, so host chrome
 * spelled in that default read as stock FLTK next to the web twin's 11px
 * Tahoma. Guest controls take the same default: the web twin inherits
 * --font-ui 11px on every guest control until set_edit_font overrides an
 * edit control's face/size, so a guest font applies only where the guest
 * sent one (fltk_edit_set_font), never as the creation default. */
static const int kEraTextSize = 11;
static void era_text(Fl_Widget* w) {
    w->labelfont(FL_HELVETICA);
    w->labelsize(kEraTextSize);
}
static void era_button(Fl_Widget* w) {
    era_text(w);
    w->box(FL_UP_BOX);
    w->color(sys_face());
    w->labelcolor(FL_BLACK);
}
static void era_input(Fl_Input* w) {
    if (!w) return;
    w->textfont(FL_HELVETICA);
    w->textsize(kEraTextSize);
    w->box(FL_DOWN_BOX);
    w->color(FL_WHITE);
    w->textcolor(FL_BLACK);
    w->cursor_color(FL_BLACK);
    /* Navy selection, the ::selection twin (win2k.css): text selected in
       an edit reads sys-sel under sys-sel-text white, as on the web. */
    w->selection_color(sys_sel());
}

/* 4px accent slab at the left edge of a host dialog, the FLTK twin of the
 * web host titlebar's inset slab (.win2k-titlebar.host). A flat Fl_Box is
 * the slab itself; guest dialogs never call this. */
static void add_host_accent(Fl_Window* win) {
    if (!win) return;
    win->begin();
    Fl_Box* slab = new Fl_Box(0, 0, 4, win->h());
    slab->box(FL_FLAT_BOX);
    slab->color(zine_accent());
    win->end();
}

/* Menubar height in pixels */
static const int MENUBAR_H = 25;

/* ───────────────────────────────────────────── helpers */

/* Map FLTK key codes to Win32 VK codes */
static int fltk_key_to_vk(int key) {
    /* Printable ASCII maps directly for letters/digits */
    if (key >= 'a' && key <= 'z') return key - 'a' + 0x41;
    if (key >= 'A' && key <= 'Z') return key;               /* already VK */
    if (key >= '0' && key <= '9') return key;
    if (key == ' ')  return 0x20;

    switch (key) {
        case FL_Escape:    return 0x1B;
        case FL_BackSpace: return 0x08;
        case FL_Tab:       return 0x09;
        case FL_Enter:     return 0x0D;
        case FL_Delete:    return 0x2E;
        case FL_Home:      return 0x24;
        case FL_End:       return 0x23;
        case FL_Page_Up:   return 0x21;
        case FL_Page_Down: return 0x22;
        case FL_Left:      return 0x25;
        case FL_Up:        return 0x26;
        case FL_Right:     return 0x27;
        case FL_Down:      return 0x28;
        case FL_Shift_L:   case FL_Shift_R:   return 0x10;
        case FL_Control_L: case FL_Control_R: return 0x11;
        case FL_Alt_L:     case FL_Alt_R:     return 0x12;
        default: break;
    }
    /* F1..F12 */
    if (key >= FL_F + 1 && key <= FL_F + 12) return 0x70 + (key - FL_F - 1);
    return 0;
}

/* ───────────────────────────────────────── custom window */

/*
 * Subclass Fl_Double_Window to intercept keyboard and window events
 * and forward them to the Zig callback.
 */
class ZineWindow : public Fl_Double_Window {
public:
    ZineWindow(int w, int h, const char* t = nullptr)
        : Fl_Double_Window(w, h, t) {}

    /* Defined out of line so the vtable is emitted once, in this
     * translation unit, rather than copied into every one that includes
     * the class. The base class already deletes through a virtual
     * destructor, so this adds no behaviour. */
    ~ZineWindow() override;

    int handle(int event) override {
        switch (event) {
            case FL_KEYBOARD: {
                /* A keystroke aimed at a host control belongs to that
                   control, not the guest -- the web twin's
                   isUiInputTarget guard: forwarding Tab or the arrows
                   from a focused spinbutton/listbox/button to the guest
                   leaves focus trapped there (WCAG 2.1.1, 2.4.3). The
                   canvas (g_canvas, untake_focus-able) and the window
                   itself still forward. Registered guest controls
                   (g_ctrls, filled by register_ctrl below this class)
                   and the menu bar are host chrome; everything else
                   (canvas focus, no focus) keeps the guest path. */
                if (Fl_Widget* f = Fl::focus()) {
                    if (f == g_menubar || (g_menubar && f->parent() == (Fl_Group*)g_menubar))
                        return Fl_Double_Window::handle(event);
                    for (int i = 0; i < g_ctrl_count; i++) {
                        if (g_ctrls[i].widget == f || (f->parent() && g_ctrls[i].widget == f->parent()))
                            return Fl_Double_Window::handle(event);
                    }
                }
                int vk = fltk_key_to_vk(Fl::event_key());
                if (vk && g_event_cb) g_event_cb(FLTK_EVT_KEY_DOWN, vk, 0);
                return 1;
            }
            case FL_KEYUP: {
                if (Fl_Widget* f = Fl::focus()) {
                    if (f == g_menubar || (g_menubar && f->parent() == (Fl_Group*)g_menubar))
                        return Fl_Double_Window::handle(event);
                    for (int i = 0; i < g_ctrl_count; i++) {
                        if (g_ctrls[i].widget == f || (f->parent() && g_ctrls[i].widget == f->parent()))
                            return Fl_Double_Window::handle(event);
                    }
                }
                int vk = fltk_key_to_vk(Fl::event_key());
                if (vk && g_event_cb) g_event_cb(FLTK_EVT_KEY_UP, vk, 0);
                return 1;
            }
            case FL_CLOSE:
                /* Don't actually close — let Zig decide */
                if (g_event_cb) g_event_cb(FLTK_EVT_CLOSE, 0, 0);
                return 1;
            case FL_PUSH: {
                int ex = Fl::event_x();
                int ey = Fl::event_y() - MENUBAR_H;
                if (ey < 0) ey = 0;
                int btn = Fl::event_button();
                if (g_event_cb) {
                    if (btn == 3) g_event_cb(FLTK_EVT_RDOWN, ex, ey);
                    else g_event_cb(FLTK_EVT_LDOWN, ex, ey);
                }
                return 1;
            }
            case FL_RELEASE: {
                int ex = Fl::event_x();
                int ey = Fl::event_y() - MENUBAR_H;
                if (ey < 0) ey = 0;
                int btn = Fl::event_button();
                if (g_event_cb) {
                    if (btn == 3) g_event_cb(FLTK_EVT_RUP, ex, ey);
                    else g_event_cb(FLTK_EVT_LUP, ex, ey);
                }
                return 1;
            }
            case FL_DRAG:
            case FL_MOVE: {
                int ex = Fl::event_x();
                int ey = Fl::event_y() - MENUBAR_H;
                if (ey < 0) ey = 0;
                if (g_event_cb) g_event_cb(FLTK_EVT_MOVE, ex, ey);
                return 1;
            }
            case FL_MOUSEWHEEL: {
                /* Win32: positive delta = wheel away from user (up). FLTK's
                   event_dy is negative when scrolling up. One notch = 120. */
                int dy = Fl::event_dy();
                int delta = (dy < 0) ? 120 : -120;
                if (g_event_cb) g_event_cb(FLTK_EVT_WHEEL, delta, 0);
                return 1;
            }
            default:
                break;
        }
        return Fl_Double_Window::handle(event);
    }

    void resize(int x, int y, int w, int h) override {
        Fl_Double_Window::resize(x, y, w, h);
        /* Re-layout: menubar at top, canvas fills the rest */
        if (g_menubar) g_menubar->resize(0, 0, w, MENUBAR_H);
        if (g_canvas)  g_canvas->resize(0, MENUBAR_H, w, h - MENUBAR_H);
        if (g_event_cb) {
            int cw = w;
            int ch = h - MENUBAR_H;
            g_event_cb(FLTK_EVT_RESIZE, cw, ch);
        }
    }
};

ZineWindow::~ZineWindow() = default;

/* ───────────────────────────────────────── menu callback */

static void menu_cb(Fl_Widget*, void* data) {
    long id = (long)data;
    if (g_event_cb) g_event_cb(FLTK_EVT_MENU_CMD, (int)id, 0);
}

/* ─────────────────────────────────── public C API impl */

extern "C" {

void fltk_init(int w, int h, const char* title) {
    Fl::lock();   /* enable FLTK multithreading */

    /* Win2K-like color scheme: the same tokens as --sys-face/--sys-window/
     * --sys-text/--sys-sel/--sys-shadow in win2k.css, named once above. */
    Fl::set_color(FL_BACKGROUND_COLOR, sys_face());
    Fl::set_color(FL_BACKGROUND2_COLOR, FL_WHITE);
    Fl::set_color(FL_FOREGROUND_COLOR, FL_BLACK);
    Fl::set_color(FL_SELECTION_COLOR, sys_sel());
    /* Disabled text is the inactive color: #808080 is 2.7:1 on the
       face, below the 4.5:1 floor for text (WCAG 1.4.3). #595959 is
       4.6:1, the same value as --sys-gray in win2k.css. */
    Fl::set_color(FL_INACTIVE_COLOR, fl_rgb_color(0x59, 0x59, 0x59));

    Fl::scheme("none");  /* classic look, closest to Win2K */

    g_window = new ZineWindow(w, h + MENUBAR_H, title);
    g_window->color(FL_BACKGROUND_COLOR);

    g_menubar = new Fl_Menu_Bar(0, 0, w, MENUBAR_H);
    era_text(g_menubar);
    /* Menu items take their face from textfont/textsize/textcolor, not
       the label font era_text spells; without them the bar read at
       FLTK's stock 14px beside every other host surface's 11px. */
    g_menubar->textfont(FL_HELVETICA);
    g_menubar->textsize(kEraTextSize);
    g_menubar->textcolor(FL_BLACK);

    g_canvas = new Fl_Box(0, MENUBAR_H, w, h);
    g_canvas->color(FL_BLACK);
    g_canvas->box(FL_FLAT_BOX);
    g_canvas->tooltip("Application display");

    g_window->end();
    g_window->resizable(g_canvas);
}

void fltk_show_window(void) {
    if (g_window) g_window->show();
}

void fltk_run_check(void) {
    Fl::check();
}

void fltk_wait(double seconds) {
    Fl::wait(seconds);
}

void fltk_watch_wake_fd(int fd) {
    /* Consume the count so the level-triggered poll blocks again. The caller
       drains its queue after fltk_wait returns. */
    Fl::add_fd(fd, FL_READ, [](FL_SOCKET ready, void*) {
        uint64_t count;
        if (read(ready, &count, sizeof(count)) < 0) return;
    }, nullptr);
}

void fltk_set_title(const char* title) {
    if (g_window) g_window->copy_label(title);
    /* FLTK exposes the tooltip as the canvas AT name: a static
       "Application display" never said which guest window it holds
       (WCAG 4.1.2), the web twin's set_title canvas name. An empty
       title keeps the creation name instead of blanking it. */
    if (g_canvas && title && title[0]) {
        char tip[576];
        snprintf(tip, sizeof(tip), "Zine guest application screen: %s", title);
        g_canvas->tooltip(tip);
    }
}

void fltk_resize_window(int x, int y, int w, int h) {
    if (g_window) g_window->resize(x, y, w, h + MENUBAR_H);
}

void fltk_set_framebuf(const unsigned char* rgba, int w, int h) {
    /* Reject unreasonable dimensions to prevent integer overflow in w*h*4 */
    if (w <= 0 || h <= 0 || w > 16384 || h > 16384) return;
    size_t sz = (size_t)w * (size_t)h * 4;
    /* Reallocate pixel buffer if size changed. Keep old dims on failure:
       recording the new size against a null buffer would skip the retry
       and leave the canvas on a stale image. */
    if (w != g_img_w || h != g_img_h) {
        unsigned char* buf = (unsigned char*)calloc(1, sz);
        if (!buf) return;
        free(g_imgbuf);
        g_imgbuf = buf;
        g_img_w = w;
        g_img_h = h;
    }
    if (!g_imgbuf) return;

    /* global_framebuf is BGRA (B,G,R,A); Fl_RGB_Image(depth=4) reads RGBA.
       Swap R and B per pixel so the native window shows the same colors as
       the web Canvas2D path (which swaps at blit time in app.js queueFrame).
       Whole little-endian words, so the compiler can vectorize it. */
    uint32_t changed = 0;
    for (size_t i = 0; i < sz; i += 4) {
        uint32_t bgra, old;
        memcpy(&bgra, rgba + i, 4);
        memcpy(&old, g_imgbuf + i, 4);
        const uint32_t swapped = (bgra & 0xFF00FF00u) | ((bgra >> 16) & 0xFFu) | ((bgra & 0xFFu) << 16);
        changed |= swapped ^ old;
        memcpy(g_imgbuf + i, &swapped, 4);
    }
    /* An idle guest repaints the same pixels on every synthetic WM_PAINT.
       The canvas already shows them; skip the upload and the redraw. */
    if (!changed && g_image && w == g_image->w() && h == g_image->h()) return;

    /* Replace the image only when its size changes. Fl_RGB_Image wraps
       g_imgbuf by reference (alloc_array==0), so at the same size the
       swapped pixels above are already the image's array; deleting and
       recreating it every frame only churned the object (and its cached
       platform pixmap on draw). uncache() drops that cached pixmap so
       the next draw re-reads g_imgbuf. Sample: FLTK Fl_Image leaves
       cached drawing to uncache(), not to new content in array.
       On a size change, install the new image on the canvas before
       deleting the old one (deleted below, after redraw): the old
       image references g_imgbuf, which the realloc above may have
       freed, and deleting it while the canvas still displayed it
       left the widget holding a dangling image. Install-before-delete
       keeps the canvas's image valid at every step. */
    Fl_RGB_Image* old_image = nullptr;
    if (!g_image || w != g_image->w() || h != g_image->h()) {
        old_image = g_image;
        g_image = new Fl_RGB_Image(g_imgbuf, w, h, 4);
        if (g_canvas) g_canvas->image(g_image);
    } else {
        g_image->uncache();
    }
    if (g_canvas) {
        g_canvas->redraw();
    }
    delete old_image;
}

void fltk_redraw(void) {
    if (g_window) g_window->redraw();
}

/*
 * Minimal JSON menu parser.
 *
 * Expected format:
 *   {"type":"set_menu","items":[
 *     {"label":"&File","children":[
 *       {"label":"&New","id":40001},
 *       {"label":"-"},            // separator
 *       {"label":"E&xit","id":40002}
 *     ]},
 *     ...
 *   ]}
 *
 * We build Fl_Menu_Bar paths like "File/New" with menu_cb and user data = id.
 */
void fltk_set_menu_json(const char* json, int len) {
    if (!g_menubar || !json || len <= 0) return;
    g_menubar->clear();

    /* Simple character-by-character state machine parser */
    /* We look for "label":"..." and "id":NNN patterns */
    /* Track nesting to build path strings like "File/New" */

    char path[512] = {0};
    int path_depth = 0;
    char parent_labels[8][128];  /* up to 8 levels deep */
    memset(parent_labels, 0, sizeof(parent_labels));

    int in_children = 0;

    /* State for current object being parsed */
    char cur_label[128] = {0};
    int  cur_id = -1;
    int  has_children = 0;

    int i = 0;
    while (i < len) {
        if (json[i] == '{') {
            /* Reset current object state */
            cur_label[0] = 0;
            cur_id = -1;
            has_children = 0;
            i++;
        } else if (json[i] == '}') {

            /* When closing an object that has a label, add it to the menu */
            if (cur_label[0] != 0) {
                /* Remove '&' accelerator markers — FLTK uses '&' differently */
                char clean_label[128] = {0};
                int ci = 0;
                for (int j = 0; cur_label[j] && ci < 126; j++) {
                    if (cur_label[j] != '&') clean_label[ci++] = cur_label[j];
                }
                clean_label[ci] = 0;

                /* Build full path using safe snprintf */
                path[0] = 0;
                {
                    int ppos = 0;
                    for (int d = 0; d < path_depth && ppos < (int)sizeof(path) - 1; d++) {
                        if (d > 0 && ppos < (int)sizeof(path) - 1)
                            ppos += snprintf(path + ppos, sizeof(path) - ppos, "/");
                        ppos += snprintf(path + ppos, sizeof(path) - ppos, "%s", parent_labels[d]);
                    }
                    if (path_depth > 0 && ppos < (int)sizeof(path) - 1)
                        snprintf(path + ppos, sizeof(path) - ppos, "/");
                }

                if (clean_label[0] == '-') {
                    /* Separator: a divider the sighted eye sees. FLTK
                       renders it from FL_MENU_DIVIDER on the previous
                       item (the same "|"/divider spelling the context
                       menu in fltk_show_context_menu uses), instead of
                       dropping the row and merging the groups it was
                       meant to separate (WCAG 1.3.1). */
                    if (path_depth > 0) {
                        char sep_path[640] = {0};
                        snprintf(sep_path, sizeof(sep_path), "%s|", path);
                        g_menubar->add(sep_path, 0, nullptr, nullptr, FL_MENU_DIVIDER);
                    }
                } else if (has_children) {
                    /* This is a submenu parent — don't add as item,
                       children will use it as path prefix */
                } else {
                    /* Leaf menu item */
                    char full_path[640] = {0};
                    snprintf(full_path, sizeof(full_path), "%s%s", path, clean_label);
                    int menu_id = (cur_id >= 0) ? cur_id : 0;
                    g_menubar->add(full_path, 0, menu_cb, (void*)(long)menu_id);
                }
            }
            i++;
        } else if (json[i] == '[') {
            /* If we just saw "children", push the current label as parent */
            if (in_children) {
                if (path_depth < 8 && cur_label[0] != 0) {
                    /* Remove '&' from parent label too */
                    int ci = 0;
                    for (int j = 0; cur_label[j] && ci < 126; j++) {
                        if (cur_label[j] != '&')
                            parent_labels[path_depth][ci++] = cur_label[j];
                    }
                    parent_labels[path_depth][ci] = 0;
                    path_depth++;
                }
                in_children = 0;
            }
            i++;
        } else if (json[i] == ']') {
            if (path_depth > 0) path_depth--;
            i++;
        } else if (json[i] == '"') {
            /* Parse a string */
            i++;
            char key[64] = {0};
            int ki = 0;
            while (i < len && json[i] != '"' && ki < 62) {
                key[ki++] = json[i++];
            }
            key[ki] = 0;
            if (i < len) i++; /* skip closing quote */

            /* Check if next is ':' (this is a key) */
            /* Skip whitespace */
            while (i < len && (json[i] == ' ' || json[i] == '\t' || json[i] == '\n' || json[i] == '\r')) i++;

            if (i < len && json[i] == ':') {
                i++; /* skip ':' */
                /* Skip whitespace */
                while (i < len && (json[i] == ' ' || json[i] == '\t' || json[i] == '\n' || json[i] == '\r')) i++;

                if (strcmp(key, "label") == 0 && i < len && json[i] == '"') {
                    /* Parse string value */
                    i++; /* skip opening quote */
                    int li = 0;
                    while (i < len && json[i] != '"' && li < 126) {
                        if (json[i] == '\\' && i + 1 < len) {
                            i++; /* skip backslash, take next char */
                        }
                        cur_label[li++] = json[i++];
                    }
                    cur_label[li] = 0;
                    if (i < len) i++; /* skip closing quote */
                } else if (strcmp(key, "id") == 0) {
                    /* Parse integer value */
                    cur_id = 0;
                    int neg = 0;
                    if (i < len && json[i] == '-') { neg = 1; i++; }
                    while (i < len && json[i] >= '0' && json[i] <= '9') {
                        cur_id = cur_id * 10 + (json[i] - '0');
                        i++;
                    }
                    if (neg) cur_id = -cur_id;
                } else if (strcmp(key, "children") == 0) {
                    has_children = 1;
                    in_children = 1;
                    /* Don't advance — the '[' will be caught by the main loop */
                } else if (strcmp(key, "type") == 0) {
                    /* Skip the value (string) */
                    if (i < len && json[i] == '"') {
                        i++;
                        while (i < len && json[i] != '"') {
                            if (json[i] == '\\' && i + 1 < len) i++;
                            i++;
                        }
                        if (i < len) i++;
                    }
                } else {
                    /* Unknown key — skip value */
                    if (i < len && json[i] == '"') {
                        i++;
                        while (i < len && json[i] != '"') {
                            if (json[i] == '\\' && i + 1 < len) i++;
                            i++;
                        }
                        if (i < len) i++;
                    } else if (i < len && (json[i] >= '0' && json[i] <= '9')) {
                        while (i < len && json[i] >= '0' && json[i] <= '9') i++;
                    } else if (i < len && (json[i] == 't' || json[i] == 'f' || json[i] == 'n')) {
                        while (i < len && json[i] != ',' && json[i] != '}' && json[i] != ']') i++;
                    }
                }
            }
            /* If not followed by ':', this was a standalone string value — already consumed */
        } else {
            i++;
        }
    }

    g_menubar->redraw();
}

void fltk_enable_menu_item(int id, int enabled) {
    if (!g_menubar) return;
    /* Search through menu items for matching user data (id) */
    for (int i = 0; i < g_menubar->size(); i++) {
        const Fl_Menu_Item* item = &g_menubar->menu()[i];
        if (item->label() && (long)item->user_data() == id) {
            /* Can't directly modify const menu — use mode() */
            if (enabled) {
                g_menubar->mode(i, g_menubar->mode(i) & ~FL_MENU_INACTIVE);
            } else {
                g_menubar->mode(i, g_menubar->mode(i) | FL_MENU_INACTIVE);
            }
            break;
        }
    }
}

void fltk_check_menu_item(int id, int checked) {
    if (!g_menubar) return;
    for (int i = 0; i < g_menubar->size(); i++) {
        const Fl_Menu_Item* item = &g_menubar->menu()[i];
        if (item->label() && (long)item->user_data() == id) {
            if (checked) {
                g_menubar->mode(i, g_menubar->mode(i) | FL_MENU_TOGGLE | FL_MENU_VALUE);
            } else {
                g_menubar->mode(i, (g_menubar->mode(i) | FL_MENU_TOGGLE) & ~FL_MENU_VALUE);
            }
            break;
        }
    }
}

/* Host message box in the era bevel model, the FLTK twin of the web
 * message box (.win2k-titlebar.host + #message-box-text in app.js):
 * sys_face window, Zine's 4px slab, wrapped guest text on the face, push
 * buttons centered below. fl_alert/fl_choice painted FLTK's stock
 * rounded dialog, so a Zine-owned prompt was the one surface that read
 * as generic FLTK instead of the era host. save_dialog_focus and
 * add_host_accent live below in the controls section, so the dialog is
 * built here without them: focus returns by re-taking the recorded
 * widget, and the slab is the same flat box add_host_accent adds. */
static int mb_result = -1;
static void mb_answer(Fl_Widget* w, void* data) {
    mb_result = (int)(long)data;
    if (w && w->window()) w->window()->hide();
}
static int host_message_box(const char* title, const char* text,
                            const char* const* labels, int n,
                            int cancel_index, Fl_Widget* saved_focus) {
    const int W = 440;
    const int BTN_W = 80;
    const int BTN_H = 26;
    const int GAP = 8;
    /* A long guest message in a fixed 96px box lost its tail with no way
       to reach it (the web twin scrolls inside its capped block). Grow
       the box with the text up to a cap, then scroll the overflow so the
       buttons always stay reachable. Width is kept within the screen so
       a small display never clips the dialog. Line wrapping is measured
       by character widths instead of a fixed chars-per-line, so
       proportional text wraps where it actually will. */
    const char* msg = text ? text : "";
    /* Measure via a scratch box: fl_font/fl_width in fl_draw.H pull X11
       headers via x.H that the isolated check-cxx build cannot see, so
       this file must not include fl_draw.H. measure_label is declared in
       Fl_Widget.H, already pulled in by every widget header. */
    Fl_Box probe(0, 0, 1, 1);
    probe.labelfont(FL_HELVETICA);
    probe.labelsize(11);
    int screen_w = Fl::w();
    int screen_h = Fl::h();
    int box_w = W;
    if (screen_w > 0 && box_w > screen_w - 16) box_w = screen_w - 16;
    if (box_w < 160) box_w = 160;
    int lines = 1;
    {
        const char* p = msg;
        int lines_counted = 0;
        while (*p) {
            const char* nl = strchr(p, '\n');
            int linelen = nl ? (int)(nl - p) : (int)strlen(p);
            int w = 0;
            lines_counted += 1;
            for (int i = 0; i < linelen; i++) {
                if (p[i] == '\t') { w += 32; continue; }
                char ch[2] = {p[i], '\0'};
                probe.label(ch);
                int cw = 0, chh = 0;
                probe.measure_label(cw, chh);
                w += cw;
                if (w > box_w - 24) { lines_counted += 1; w = cw; }
            }
            if (!nl) break;
            p = nl + 1;
        }
        if (lines_counted >= 1) lines = lines_counted;
    }
    const int line_h = 14;
    int TEXT_H = 12 + lines * line_h;
    const int TEXT_CAP = 240;
    if (TEXT_H > TEXT_CAP) TEXT_H = TEXT_CAP;
    if (screen_h > 0) {
        const int max_h = screen_h - 16;
        const int need = 12 + TEXT_H + 10 + BTN_H + 12;
        if (need > max_h && max_h > 12 + 10 + BTN_H + 12 + line_h) {
            TEXT_H = max_h - (12 + 10 + BTN_H + 12);
        }
    }
    const int H = 12 + TEXT_H + 10 + BTN_H + 12;
    Fl_Window win(box_w, H, title ? title : "");
    win.color(sys_face());
    win.begin();
    Fl_Box slab(0, 0, 4, H);
    slab.box(FL_FLAT_BOX);
    slab.color(zine_accent());
    /* Scrolled wrapped text, the FLTK twin of the web box's capped
       block: a vertical scroll group over one wrapped line-box per
       guest line, so a long message scrolls instead of clipping away.
       (Fl_Text_Display pulls X11 headers the isolated check-cxx build
       cannot see; Fl_Scroll does not.) */
    {
        Fl_Scroll body(4, 12, box_w - 4, TEXT_H);
        body.box(FL_NO_BOX);
        body.type(Fl_Scroll::VERTICAL_ALWAYS);
        body.begin();
        Fl_Pack line_pack(4, 12, box_w - 20, 0);
        line_pack.type(Fl_Pack::VERTICAL);
        const int inner_w = box_w - 20;
        const int per_line = inner_w / 7 > 1 ? inner_w / 7 : 1;
        const char* p = msg;
        while (true) {
            const char* nl = strchr(p, '\n');
            int raw_len = nl ? (int)(nl - p) : (int)strlen(p);
            int segs = raw_len <= 0 ? 1 : (raw_len + per_line - 1) / per_line;
            for (int s = 0; s < segs; s++) {
                int off = s * per_line;
                int take = raw_len - off;
                if (take > per_line) take = per_line;
                if (take < 0) take = 0;
                char seg[512];
                if (take >= (int)sizeof(seg)) take = (int)sizeof(seg) - 1;
                memcpy(seg, p + off, (size_t)take);
                seg[take] = '\0';
                Fl_Box* line = new Fl_Box(0, 0, inner_w, line_h, seg);
                line->box(FL_NO_BOX);
                line->align(FL_ALIGN_LEFT | FL_ALIGN_TOP);
                line->labelcolor(FL_FOREGROUND_COLOR);
                line->labelsize(11);
            }
            if (!nl) break;
            p = nl + 1;
        }
        line_pack.end();
        body.end();
    }
    Fl_Button* first = nullptr;
    const int total = n * BTN_W + (n > 0 ? (n - 1) * GAP : 0);
    int x = (W - total) / 2;
    for (int i = 0; i < n; i++) {
        Fl_Button* b = new Fl_Button(x, 12 + TEXT_H + 10, BTN_W, BTN_H, labels[i]);
        era_button(b);
        b->callback(mb_answer, (void*)(long)i);
        if (!first) first = b;
        x += BTN_W + GAP;
    }
    win.end();
    win.set_modal();
    win.show();
    if (first) first->take_focus();
    mb_result = -1;
    while (win.shown()) Fl::wait();
    win.hide();
    if (saved_focus && saved_focus->window() && saved_focus->visible() &&
        saved_focus->active()) {
        saved_focus->take_focus();
    } else if (g_window && g_window->shown()) {
        g_window->take_focus();
    }
    if (mb_result < 0 || mb_result >= n) return cancel_index;
    return mb_result;
}

void fltk_alert(const char* title, const char* text) {
    const char* labels[] = {"OK"};
    (void)host_message_box(title, text, labels, 1, 0, Fl::focus());
}

int fltk_message_box(const char* title, const char* text, const char* b0, const char* b1, const char* b2, int cancel_index) {
    const char* labels[3] = {b0 ? b0 : "", b1 ? b1 : "", b2 ? b2 : ""};
    const char* present[3] = {nullptr, nullptr, nullptr};
    int n = 0;
    for (int i = 0; i < 3; i++) if (labels[i][0]) present[n++] = labels[i];
    if (n == 0) {
        const char* ok[] = {"OK"};
        return host_message_box(title, text, ok, 1, cancel_index, Fl::focus());
    }
    return host_message_box(title, text, present, n, cancel_index, Fl::focus());
}

void fltk_lock(void) {
    Fl::lock();
}

void fltk_unlock(void) {
    Fl::unlock();
}

void fltk_set_event_callback(fltk_event_cb cb) {
    g_event_cb = cb;
}

}  /* extern "C" */

/* ───────────────────────────────────────── controls */

#include <FL/Fl_Button.H>
#include <FL/Fl_Check_Button.H>
#include <FL/Fl_Round_Button.H>
#include <FL/Fl_Hold_Browser.H>
#include <FL/Fl_Choice.H>
#include <FL/Fl_Tabs.H>
#include <FL/Fl_Group.H>
#include <FL/Fl_Color_Chooser.H>
#include <FL/Fl_Progress.H>
#include <FL/Fl_Menu_Button.H>
#include <FL/Fl_Slider.H>
#include <FL/Fl_Spinner.H>
#include <FL/Fl_PNG_Image.H>

/* Era wells for the list/combo family: the FLTK twins of the web theme's
 * sunk white wells with navy selection (select.win2k-combo, ::selection).
 * Defined here, below the widget includes that complete Fl_Browser_ and
 * Fl_Choice; the top-of-file helpers predate those includes and cannot
 * name the types. The navy is sys_sel(), as FL_SELECTION_COLOR in
 * fltk_init already banks it -- spelled per widget, as the progress bar
 * below does, so the well does not depend on the global surviving a
 * future scheme change. POPUP list frames take the sunk box too. */
static void era_browser(Fl_Browser_* w) {
    if (!w) return;
    w->textfont(FL_HELVETICA);
    w->textsize(kEraTextSize);
    w->textcolor(FL_BLACK);
    w->box(FL_DOWN_BOX);
    w->color(FL_WHITE);
    w->selection_color(sys_sel());
}
static void era_choice(Fl_Choice* w) {
    if (!w) return;
    era_text(w);
    w->textfont(FL_HELVETICA);
    w->textsize(kEraTextSize);
    w->textcolor(FL_BLACK);
    w->box(FL_THIN_DOWN_BOX);
    w->color(FL_WHITE);
    w->selection_color(sys_sel());
    w->down_box(FL_DOWN_BOX);
}

/* Control registry: Win32 control id -> FLTK widget (storage declared
   with the globals above, where the window key guard reads it). The
   class is kept so a text update routes by kind: a value control's
   text is its value, not its name (WCAG 4.1.2) -- see
   fltk_update_control_text. */

static Fl_Widget* find_ctrl(int id) {
    for (int i = 0; i < g_ctrl_count; i++) {
        if (g_ctrls[i].id == id) return g_ctrls[i].widget;
    }
    return nullptr;
}

static CtrlEntry* find_ctrl_entry(int id) {
    for (int i = 0; i < g_ctrl_count; i++) {
        if (g_ctrls[i].id == id) return &g_ctrls[i];
    }
    return nullptr;
}

static void register_ctrl(int id, Fl_Widget* w, const char* cls = nullptr) {
    if (g_ctrl_count < 128) {
        g_ctrls[g_ctrl_count].id = id;
        g_ctrls[g_ctrl_count].widget = w;
        g_ctrls[g_ctrl_count].cls[0] = 0;
        if (cls) {
            strncpy(g_ctrls[g_ctrl_count].cls, cls, sizeof(g_ctrls[g_ctrl_count].cls) - 1);
            g_ctrls[g_ctrl_count].cls[sizeof(g_ctrls[g_ctrl_count].cls) - 1] = 0;
        }
        g_ctrl_count++;
    }
}

static int ctrl_id_of(Fl_Widget* wgt) {
    for (int i = 0; i < g_ctrl_count; i++) {
        if (g_ctrls[i].widget == wgt) return g_ctrls[i].id;
    }
    return 0;
}

/* Strip Win32 '&' accelerator markers for display */
static void strip_accel(char* out, const char* in, size_t cap) {
    size_t o = 0;
    for (size_t i = 0; in[i] && o + 1 < cap; i++) {
        if (in[i] == '&' && in[i+1] == '&') { out[o++] = '&'; i++; }
        else if (in[i] == '&') { /* skip */ }
        else out[o++] = in[i];
    }
    out[o] = 0;
}

void fltk_add_control(const char* cls, int id, int x, int y, int w, int h,
                      unsigned style, const char* text) {
    (void)style;
    if (!g_window) return;
    Fl_Widget* wid = find_ctrl(id);
    if (wid) { wid->show(); return; }

    char label[512];
    strip_accel(label, text ? text : "", sizeof(label));

    int cy = y + MENUBAR_H; /* below the menu bar */

    if (cls && strstr(cls, "Button")) {
        const unsigned bs_type = style & 0xF;
        Fl_Button* b;
        if (bs_type == 2 || bs_type == 3) {
            /* BS_CHECKBOX / BS_AUTOCHECKBOX */
            b = new Fl_Check_Button(x, cy, w, h, label[0] ? label : nullptr);
        } else if (bs_type == 4 || bs_type == 9) {
            /* BS_RADIOBUTTON / BS_AUTORADIOBUTTON */
            b = new Fl_Round_Button(x, cy, w, h, label[0] ? label : nullptr);
        } else {
            b = new Fl_Button(x, cy, w, h, label[0] ? label : nullptr);
        }
        era_text(b);
        /* Raised face like .win2k-button; check/radio keep FLTK's own
           glyph boxes but take the era label face above. */
        if (!(bs_type == 2 || bs_type == 3 || bs_type == 4 || bs_type == 9)) {
            b->box(FL_UP_BOX);
            b->color(sys_face());
            b->labelcolor(FL_BLACK);
        }
        b->callback([](Fl_Widget* wgt, void*) {
            if (g_event_cb) {
                /* Find the control id from the widget */
                int cid = 0;
                for (int i = 0; i < g_ctrl_count; i++) {
                    if (g_ctrls[i].widget == wgt) { cid = g_ctrls[i].id; break; }
                }
                g_event_cb(FLTK_EVT_MENU_CMD, cid, 0);
            }
        });
        wid = b;
    } else if (cls && strstr(cls, "SysTabControl32")) {
        Fl_Tabs* tabs = new Fl_Tabs(x, cy, w, h);
        era_text(tabs);
        /* Face panel and face tabs like .win2k-tab-control/.win2k-tab:
           the active tab is told apart by FLTK's raised tab box, not by
           a navy fill the web tab strip never paints. */
        tabs->color(sys_face());
        tabs->selection_color(sys_face());
        tabs->box(FL_UP_BOX);
        /* FLTK exposes the tooltip as the AT name; a tab strip without one
           is announced as bare "tabs" (WCAG 4.1.2). */
        tabs->tooltip(label[0] ? label : "Tabs");
        /* Selecting a tab must reach the guest, or the panel changes in
           silence (WCAG 2.1.1, 4.1.2), mirroring the web tab strip. */
        tabs->callback([](Fl_Widget* wgt, void*) {
            if (g_event_cb) g_event_cb(FLTK_EVT_MENU_CMD, ctrl_id_of(wgt), 0);
        });
        wid = tabs;
    } else if (cls && strstr(cls, "SysListView32")) {
        Fl_Hold_Browser* lb = new Fl_Hold_Browser(x, cy, w, h);
        era_browser(lb);
        lb->tooltip(label[0] ? label : "List");
        /* Keyboard selection must reach the guest, or arrowing through
           the list changes the highlight in silence (WCAG 2.1.1). */
        lb->callback([](Fl_Widget* wgt, void*) {
            if (g_event_cb) g_event_cb(FLTK_EVT_MENU_CMD, ctrl_id_of(wgt), 0);
        });
        wid = lb;
    } else if (cls && strstr(cls, "SysTreeView32")) {
        Fl_Hold_Browser* tb = new Fl_Hold_Browser(x, cy, w, h);
        era_browser(tb);
        tb->tooltip(label[0] ? label : "Tree");
        tb->callback([](Fl_Widget* wgt, void*) {
            if (g_event_cb) g_event_cb(FLTK_EVT_MENU_CMD, ctrl_id_of(wgt), 0);
        });
        wid = tb;
    } else if (cls && strstr(cls, "ComboBox")) {
        Fl_Choice* c = new Fl_Choice(x, cy, w, h, label[0] ? label : nullptr);
        era_choice(c);
        c->callback([](Fl_Widget* wgt, void*) {
            if (g_event_cb) {
                int cid = 0;
                for (int i = 0; i < g_ctrl_count; i++) {
                    if (g_ctrls[i].widget == wgt) { cid = g_ctrls[i].id; break; }
                }
                g_event_cb(FLTK_EVT_MENU_CMD, cid, 0);
            }
        });
        wid = c;
    } else if (cls && strstr(cls, "msctls_progress32")) {
        Fl_Progress* p = new Fl_Progress(x, cy, w, h);
        era_text(p);
        p->minimum(0);
        p->maximum(100);
        p->value(0);
        p->box(FL_DOWN_BOX);
        p->color(FL_WHITE);
        /* The era selection navy (sys_sel()), as set by FL_SELECTION_COLOR
           in fltk_init: selection_color() takes an Fl_Color index. */
        p->selection_color(sys_sel());
        /* Tooltip is the AT name in FLTK; an unnamed bar announces as bare
           "progress" with no percent (WCAG 4.1.2). Same pattern as the
           tabs/list/slider below. */
        p->tooltip(label[0] ? label : "Progress");
        wid = p;
    } else if (cls && strstr(cls, "msctls_statusbar32")) {
        /* Status bar: sunken box pinned to the bottom of the client area */
        Fl_Box* sb = new Fl_Box(0, 0, 0, 0);
        era_text(sb);
        sb->box(FL_DOWN_BOX);
        sb->color(FL_BACKGROUND_COLOR);
        sb->labelcolor(FL_FOREGROUND_COLOR);
        sb->align(FL_ALIGN_LEFT | FL_ALIGN_INSIDE | FL_ALIGN_CLIP);
        if (label[0]) sb->copy_label(label);
        wid = sb;
    } else if (cls && strstr(cls, "msctls_trackbar32")) {
        Fl_Slider* sl = new Fl_Slider(x, cy, w, h, nullptr);
        era_text(sl);
        sl->type(FL_HORIZONTAL);
        sl->minimum(0);
        sl->maximum(100);
        sl->value(0);
        /* Sunk face track like the web trackbar well (cf. the volume
           slider's sunken track); the thumb keeps the classic raised
           box over the face global. */
        sl->box(FL_DOWN_BOX);
        sl->color(sys_face());
        /* Same tooltip-as-name pattern as the font/print fields (WCAG 4.1.2). */
        sl->tooltip(label[0] ? label : "Slider");
        /* Without this a keyboard arrow changes the value in silence and
           the guest is never told (WCAG 2.1.1, 4.1.2). */
        sl->callback([](Fl_Widget* wgt, void*) {
            if (g_event_cb) g_event_cb(FLTK_EVT_MENU_CMD, ctrl_id_of(wgt), 0);
        });
        wid = sl;
    } else if (cls && strstr(cls, "msctls_updown32")) {
        Fl_Spinner* sp = new Fl_Spinner(x, cy, w, h);
        sp->minimum(0);
        sp->maximum(100);
        sp->value(0);
        sp->textfont(FL_HELVETICA);
        sp->textsize(kEraTextSize);
        /* White well with navy selection like era_input's, spelled on
           the inner input the spinner delegates color() to. */
        sp->textcolor(FL_BLACK);
        sp->color(FL_WHITE);
        sp->selection_color(sys_sel());
        sp->tooltip(label[0] ? label : "Value");
        sp->callback([](Fl_Widget* wgt, void*) {
            if (g_event_cb) g_event_cb(FLTK_EVT_MENU_CMD, ctrl_id_of(wgt), 0);
        });
        wid = sp;
    } else if (cls && strstr(cls, "SysDateTimePick32")) {
        /* The date text is the guest's current value, not a name: a tooltip
           of "2000-01-01" announced the value as the field's name (WCAG
           4.1.2). Name it "Date", like the web pick's fallback. */
        Fl_Box* dt = new Fl_Box(x, cy, w, h, label[0] ? label : "2000-01-01");
        era_text(dt);
        dt->box(FL_DOWN_BOX);
        dt->color(FL_WHITE);
        dt->align(FL_ALIGN_INSIDE | FL_ALIGN_LEFT | FL_ALIGN_CLIP);
        dt->tooltip("Date");
        wid = dt;
    } else {
        Fl_Box* bx = new Fl_Box(x, cy, w, h, label[0] ? label : nullptr);
        era_text(bx);
        bx->box(FL_FLAT_BOX);
        bx->align(FL_ALIGN_LEFT | FL_ALIGN_INSIDE | FL_ALIGN_CLIP);
        wid = bx;
    }

    register_ctrl(id, wid, cls);

    /* Status bar: pin to the bottom on window resize */
    if (cls && strstr(cls, "msctls_statusbar32")) {
        wid->resize(0, g_window->h() - MENUBAR_H - 20, g_window->w(), 20);
    }
    wid->show();
}

/* Status-bar panes live beside the msctls_statusbar32 Fl_Box created in
 * fltk_add_control: the container spans the window width, panes are
 * children laid out left-to-right with equal width except the last pane,
 * which takes the remainder — the web handler's flex layout (app.js
 * set_statusbar_parts: every pane but the last is flex:none). Text on a
 * pane is its label; with no panes, part 0 writes the container label,
 * the web fallback. */
static Fl_Widget* find_statusbar_container(void) {
    for (int i = 0; i < g_ctrl_count; i++) {
        Fl_Widget* w = g_ctrls[i].widget;
        if (w) {
            Fl_Box* box = dynamic_cast<Fl_Box*>(w);
            if (box && w->x() == 0 && w->h() == 20) return w;
        }
    }
    return nullptr;
}

static Fl_Box** g_sb_panes = nullptr;
static int g_sb_pane_count = 0;
static int g_sb_pane_cap = 0;

static void sb_layout_panes(Fl_Widget* container) {
    if (!container || g_sb_pane_count <= 0) return;
    int total = container->w();
    int each = total / g_sb_pane_count;
    int x = container->x();
    for (int i = 0; i < g_sb_pane_count; i++) {
        int pw = (i == g_sb_pane_count - 1) ? (total - each * (g_sb_pane_count - 1)) : each;
        if (pw < 0) pw = 0;
        Fl_Box* pane = g_sb_panes[i];
        if (pane) pane->resize(x, container->y(), pw, container->h());
        x += pw;
    }
}

void fltk_statusbar_set_parts(int count) {
    Fl_Widget* container = find_statusbar_container();
    if (!container) return;
    for (int i = 0; i < g_sb_pane_count; i++) {
        if (g_sb_panes[i]) delete g_sb_panes[i];
    }
    g_sb_pane_count = 0;
    container->copy_label(nullptr);
    if (count <= 0) { container->redraw(); return; }
    if (count > g_sb_pane_cap) {
        Fl_Box** grown = (Fl_Box**)realloc(g_sb_panes, (size_t)count * sizeof(Fl_Box*));
        if (!grown) return;
        g_sb_panes = grown;
        g_sb_pane_cap = count;
    }
    Fl_Window* win = container->window();
    for (int i = 0; i < count; i++) {
        Fl_Box* pane = new Fl_Box(0, container->y(), 0, container->h(), "");
        era_text(pane);
        pane->box(FL_FLAT_BOX);
        pane->color(container->color());
        pane->labelcolor(container->labelcolor());
        pane->align(FL_ALIGN_LEFT | FL_ALIGN_INSIDE | FL_ALIGN_CLIP);
        if (win) { win->begin(); win->end(); }
        pane->show();
        g_sb_panes[i] = pane;
        g_sb_pane_count += 1;
    }
    sb_layout_panes(container);
    container->redraw();
}

void fltk_statusbar_set_text(int part, const char* text) {
    const char* t = text ? text : "";
    if (g_sb_pane_count > 0 && part >= 0 && part < g_sb_pane_count) {
        if (g_sb_panes[part]) g_sb_panes[part]->copy_label(t);
        return;
    }
    Fl_Widget* container = find_statusbar_container();
    if (container) container->copy_label(t);
}

void fltk_update_control_text(int id, const char* text) {
    CtrlEntry* e = find_ctrl_entry(id);
    if (!e || !e->widget) return;
    Fl_Widget* w = e->widget;
    char label[512];
    strip_accel(label, text ? text : "", sizeof(label));
    /* Route by kind, as the web path does (app.js update_control_text):
       for a value control the guest text is its current value, not its
       name, so it must never overwrite the tooltip name a screen reader
       speaks (WCAG 4.1.2) — a progress/slider/spinner/date update here
       used to rename the control to "40" or "2000-01-01". The FLTK types
       are the check; the class only breaks the Fl_Box tie between the
       status bar (label is the message) and the date pick (label is the
       value). */
    if (dynamic_cast<Fl_Progress*>(w) || dynamic_cast<Fl_Slider*>(w) ||
        dynamic_cast<Fl_Spinner*>(w) || dynamic_cast<Fl_Hold_Browser*>(w) ||
        dynamic_cast<Fl_Tabs*>(w)) {
        if (label[0]) w->tooltip(label);
        return;
    }
    if (Fl_Input* in = dynamic_cast<Fl_Input*>(w)) {
        in->value(label);
        return;
    }
    if (e->cls[0] && strstr(e->cls, "SysDateTimePick32")) return;
    if (Fl_Choice* ch = dynamic_cast<Fl_Choice*>(w)) {
        /* A combo's text is the chosen entry: keep the name it was
           created with and show the entry as text, not as the name. */
        ch->copy_label(ch->label() ? ch->label() : label);
        return;
    }
    /* Button/Static/status bar: the text is the visible caption. An empty
       update keeps the caption the guest drew at creation: copy_label(null)
       blanked the button, and a button with no name is invisible to AT
       (WCAG 4.1.2). The web path's setGuestText keeps it the same way. */
    if (label[0]) w->copy_label(label);
}

void fltk_update_control_value(int id, int value) {
    Fl_Progress* p = dynamic_cast<Fl_Progress*>(find_ctrl(id));
    if (p) {
        p->value((double)value);
        /* The bar's range is fixed 0..100 here, so the value is the percent;
           restate it in the tooltip so the name carries the progress a
           screen reader speaks (WCAG 4.1.2), instead of a bare "Progress".
           Strip the previous ", N percent" first, or the name grows on
           every update. */
        char base[64];
        const char* cur = p->tooltip() ? p->tooltip() : "Progress";
        const char* comma = strstr(cur, ", ");
        size_t n = comma ? (size_t)(comma - cur) : strlen(cur);
        if (n >= sizeof(base)) n = sizeof(base) - 1;
        memcpy(base, cur, n);
        base[n] = 0;
        char tip[80];
        snprintf(tip, sizeof(tip), "%s, %d percent", base, value);
        p->tooltip(tip);
    }
    Fl_Slider* sl = dynamic_cast<Fl_Slider*>(find_ctrl(id));
    if (sl) sl->value((double)value);
    Fl_Spinner* sp = dynamic_cast<Fl_Spinner*>(find_ctrl(id));
    if (sp) sp->value((double)value);
}


/* Focus held before a modal/host dialog opened, restored when it hides.
 * Without it focus is left on the hidden dialog: a keyboard user tabs into
 * nothing and a screen reader has no anchor in the main window (WCAG 2.4.3).
 * Mirrors hideDialog's dialogReturnFocus on the web path. */
static Fl_Widget* saved_dialog_focus = nullptr;
static void save_dialog_focus(void) {
    saved_dialog_focus = Fl::focus();
}
static void restore_dialog_focus(void) {
    Fl_Widget* saved = saved_dialog_focus;
    saved_dialog_focus = nullptr;
    if (saved && saved->window() && saved->window()->shown() &&
        saved->visible() && saved->active()) {
        saved->take_focus();
    } else if (g_window && g_window->shown()) {
        g_window->take_focus();
    }
}

/* Host-dialog keys for the providers below (font/print/find/page-setup/
   color): Enter runs the dialog's default button and Escape runs Cancel,
   mirroring the web dialog's onkeydown trap and dismissDialog (WCAG
   2.1.1). FLTK windows do neither on their own: Enter with no default
   button, and the window close box, merely hide the window, so a keyboard
   user in a native dialog could neither confirm from a text field nor
   report a cancel -- the guest blocked in its modal read loop forever.
   Enter in a multiline field still inserts the newline; Escape never
   confirms a half-typed value. The guest dialog (ZineDialogWindow) runs
   the same pair through its own handle(). */
static Fl_Button* g_host_default = nullptr;
static Fl_Button* g_host_cancel = nullptr;
static int host_dialog_key(int ev) {
    if (ev == FL_KEYDOWN && Fl::event_key() == FL_Enter) {
        Fl_Input* in = Fl::focus() ? dynamic_cast<Fl_Input*>(Fl::focus()) : nullptr;
        if (in && in->type() == FL_MULTILINE_INPUT) return 0;
        if (g_host_default && g_host_default->visible() && g_host_default->active()) {
            g_host_default->do_callback();
            return 1;
        }
        return 0;
    }
    if (ev == FL_KEYDOWN && Fl::event_key() == FL_Escape) {
        if (g_host_cancel && g_host_cancel->visible() && g_host_cancel->active()) {
            g_host_cancel->do_callback();
            return 1;
        }
        return 0;
    }
    return 0;
}
class ZineHostWindow : public Fl_Window {
public:
    ZineHostWindow(int w, int h, const char* t) : Fl_Window(w, h, t) {}
    int handle(int ev) override;
};
// Key function out of line: emitting this vtable in every TU is the
// -Wweak-vtables error the C++ gate rejects.
int ZineHostWindow::handle(int ev) {
    if (host_dialog_key(ev)) return 1;
    /* FL_CLOSE is the window close box (and Alt+F4): route it to
       Cancel so the guest hears the dismissal instead of a window
       that hides itself while the guest stays blocked (WCAG 2.1.1). */
    if (ev == FL_CLOSE && g_host_cancel &&
        g_host_cancel->visible() && g_host_cancel->active()) {
        g_host_cancel->do_callback();
        return 1;
    }
    return Fl_Window::handle(ev);
}

void fltk_open_color_dialog(unsigned initial) {
    static Fl_Window* cw = nullptr;
    save_dialog_focus();
    if (cw) { delete cw; cw = nullptr; }
    g_host_default = nullptr;
    g_host_cancel = nullptr;
    cw = new ZineHostWindow(320, 220, "Choose Color");
    cw->color(sys_face());
    add_host_accent(cw);
    Fl_Color_Chooser* cc = new Fl_Color_Chooser(10, 10, 300, 160);
    /* Face ground like the host window it floats on. The chooser's own
       mode Fl_Choice is a private member the bridge cannot reach; it
       takes the global palette (FL_SELECTION_COLOR/sys_sel in fltk_init)
       instead -- the one stock control left unspelled here. */
    cc->color(sys_face());
    /* FLTK exposes the tooltip as the AT name; an unnamed chooser is
       announced bare, with no word for what it picks (WCAG 4.1.2). */
    cc->tooltip("Color");
    /* initial is 0x00RRGGBB */
    cc->rgb((initial >> 16) & 0xFF, (initial >> 8) & 0xFF, initial & 0xFF);
    Fl_Button* ok = new Fl_Button(150, 180, 70, 26, "OK");
    era_button(ok);
    Fl_Button* cancel = new Fl_Button(230, 180, 70, 26, "Cancel");
    era_button(cancel);
    ok->callback([](Fl_Widget* w, void* d) {
        Fl_Color_Chooser* ch = (Fl_Color_Chooser*)d;
        /* r()/g()/b() return 0..1 doubles; round back to 0..255 the same
           way fl_color_chooser() does for uchar outputs. */
        unsigned char r = (unsigned char)(ch->r() * 255.0 + 0.5);
        unsigned char g = (unsigned char)(ch->g() * 255.0 + 0.5);
        unsigned char b = (unsigned char)(ch->b() * 255.0 + 0.5);
        unsigned rgb = ((unsigned)r << 16) | ((unsigned)g << 8) | b;
        if (g_event_cb) g_event_cb(FLTK_EVT_COLOR_SEL, (int)rgb, 0);
        Fl_Window* ww = w->window();
        ww->hide();
        restore_dialog_focus();
    }, cc);
    cancel->callback([](Fl_Widget* w, void*) {
        if (g_event_cb) g_event_cb(FLTK_EVT_COLOR_SEL, -1, 0);
        w->window()->hide();
        restore_dialog_focus();
    });
    /* Enter confirms, Escape/close-box cancel (host_dialog_key above),
       as the web chooser's OK default and dismissDialog twin do. */
    g_host_default = ok;
    g_host_cancel = cancel;
    cw->end();
    cw->set_modal();
    cw->show();
    /* A modal that never takes focus leaves a keyboard user tabbing
       through the window behind it (WCAG 2.4.3); land on the chooser,
       the web twin's first control. */
    cc->take_focus();
    Fl::check();
}

void fltk_set_control_color(int id, unsigned color) {
    Fl_Widget* wid = find_ctrl(id);
    if (!wid) return;
    unsigned char r = (color >> 16) & 0xFF;
    unsigned char g = (color >> 8) & 0xFF;
    unsigned char b = color & 0xFF;
    wid->color(fl_rgb_color(r, g, b));
    wid->redraw();
}

void fltk_set_listbox_items(int id, const char* items) {
    Fl_Widget* wid = find_ctrl(id);
    if (!wid) return;
    Fl_Hold_Browser* lb = dynamic_cast<Fl_Hold_Browser*>(wid);
    Fl_Choice* ch = dynamic_cast<Fl_Choice*>(wid);
    Fl_Tabs* tabs = dynamic_cast<Fl_Tabs*>(wid);
    if (!lb && !ch && !tabs) return;
    if (lb) lb->clear();
    if (ch) ch->clear();
    if (tabs) tabs->clear();
    if (!items) return;
    const char* start = items;
    for (const char* p = items;; p++) {
        if (*p == '\n' || *p == '\0') {
            int len = (int)(p - start);
            if (len > 0) {
                char* tmp = (char*)malloc(len + 1);
                memcpy(tmp, start, len);
                tmp[len] = 0;
                if (lb) lb->add(tmp);
                if (ch) ch->add(tmp);
                if (tabs) {
                    Fl_Group* g = new Fl_Group(0, 0, tabs->w(), tabs->h() - 20, tmp);
                    era_text(g);
                    g->color(sys_face());
                    g->selection_color(sys_face());
                    tabs->add(g);
                    g->end();
                }
                free(tmp);
            }
            if (*p == '\0') break;
            start = p + 1;
        }
    }
    if (lb) lb->redraw();
    if (ch) ch->redraw();
    if (tabs) tabs->redraw();
}

void fltk_set_control_checked(int id, int checked) {
    Fl_Widget* wid = find_ctrl(id);
    if (!wid) return;
    if (Fl_Check_Button* cb = dynamic_cast<Fl_Check_Button*>(wid)) {
        cb->value(checked ? 1 : 0);
        cb->redraw();
    } else if (Fl_Round_Button* rb = dynamic_cast<Fl_Round_Button*>(wid)) {
        rb->value(checked ? 1 : 0);
        rb->redraw();
    }
}

void fltk_update_control_range(int id, int min, int max) {
    Fl_Progress* p = dynamic_cast<Fl_Progress*>(find_ctrl(id));
    if (p) {
        /* A guest PBM_SETRANGE with max <= min has no span to fill; handing
           FLTK an inverted/degenerate range makes its draw divide by the
           (non-positive) span. Collapse to the empty interval at min, the
           same value the web backend reports for a degenerate range. */
        const double lo = (double)min;
        const double hi = (max > min) ? (double)max : lo;
        p->minimum(lo);
        p->maximum(hi);
    }
}

/* ───────────────────────────────────── context menu */

/* Minimal JSON scan for {"id":N,"text":"..."} and "separator":true */
void fltk_show_context_menu(int x, int y, const char* json, int len) {
    if (!g_window) return;

    Fl_Menu_Button* menu = new Fl_Menu_Button(x, y + MENUBAR_H, 1, 1);
    menu->type(Fl_Menu_Button::POPUP3);
    /* Same era menu face as the menu bar (fltk_init): FLTK's popup
       default read at stock size/colour beside it. */
    menu->textfont(FL_HELVETICA);
    menu->textsize(kEraTextSize);
    menu->textcolor(FL_BLACK);

    int idx = 0;
    while (idx < len) {
        /* find next "id":N */
        const char* id_pos = strstr(json + idx, "\"id\":");
        if (!id_pos || id_pos - json >= len) break;
        int id = atoi(id_pos + 5);

        const char* sep_pos = strstr(id_pos, "\"separator\":true");
        if (sep_pos && sep_pos < strstr(id_pos, "\"id\":") + 0) {
            /* keep scanning below */
        }

        /* find "text":"..." */
        const char* tpos = strstr(id_pos, "\"text\":\"");
        char text[256] = "";
        if (tpos && tpos - json < len) {
            const char* tstart = tpos + 8;
            const char* tend = tstart;
            while (*tend && *tend != '"' && tend - json < len) tend++;
            size_t n = (size_t)(tend - tstart);
            if (n >= sizeof(text)) n = sizeof(text) - 1;
            memcpy(text, tstart, n);
            text[n] = 0;
            /* unescape \\\" and \\n minimally */
            char out[256]; size_t o = 0;
            for (size_t i = 0; i < n && o + 1 < sizeof(out); i++) {
                if (text[i] == '\\' && i + 1 < n) {
                    if (text[i+1] == 'n') { out[o++] = '\n'; i++; }
                    else if (text[i+1] == '"') { out[o++] = '"'; i++; }
                    else if (text[i+1] == '\\') { out[o++] = '\\'; i++; }
                    else out[o++] = text[i];
                } else out[o++] = text[i];
            }
            out[o] = 0;
            memcpy(text, out, o + 1);
        }

        bool separator = false;
        const char* sp = strstr(id_pos, "\"separator\":true");
        if (sp && sp - json < len && sp < tpos) separator = true;

        if (separator) {
            /* A divider the sighted eye sees and the ear skips: FLTK
               names this entry "|" with FL_MENU_DIVIDER so it renders
               as the hairline the web popup draws, and a screen reader
               walks past it instead of reading a stray separator row
               as a command it cannot choose (WCAG 4.1.2). */
            menu->add("|", 0, nullptr, nullptr, FL_MENU_DIVIDER);
        } else {
            menu->add(text[0] ? text : "Item", 0,
                      [](Fl_Widget*, void* data) {
                          if (g_event_cb) g_event_cb(FLTK_EVT_MENU_CMD, (int)(intptr_t)data, 0);
                      },
                      (void*)(intptr_t)id);
        }

        /* advance past this item's closing "}" */
        const char* close = strchr(id_pos, '}');
        idx = close ? (int)(close - json) + 1 : len;
    }

    menu->popup();
    delete menu;
}

/* ─────────────────────────────────── modal dialogs */

#include <FL/Fl_Input.H>

/* Dialog-unit -> pixel scale (matches the web frontend) */
static const float DLG_SCALE_X = 1.75f;
static const float DLG_SCALE_Y = 1.875f;

// Dialog-unit -> pixel conversion shared with the web renderer, which
// rounds (Math.round in app.js). A bare (int) cast truncates: a 10-unit
// control lands at 17px here and 18px on the web path (10 * 1.75 = 17.5),
// and consecutive controls drift apart by a pixel each. Round to nearest,
// half away from zero for negative origins, matching the web path and
// MapDialogRect.
static int dlgToPx(float units, float scale) {
    float px = units * scale;
    return (int)(px >= 0.0f ? px + 0.5f : px - 0.5f);
}

static Fl_Window* g_dialog = nullptr;

/* Static captions placed in the open dialog, in dialog units, so a field
 * can borrow the caption drawn beside it as its AT name (WCAG 4.1.2) —
 * the FLTK twin of siblingCaption in app.js. Reset per dialog. */
struct DlgCaption { int x, y; char label[512]; };
static DlgCaption g_dlg_captions[64];
static int g_dlg_caption_count = 0;
static const char* dlg_caption_for(int x, int y) {
    const DlgCaption* best = nullptr;
    for (int i = 0; i < g_dlg_caption_count; i++) {
        const DlgCaption* c = &g_dlg_captions[i];
        if (c->x < x && abs(c->y - y) < 10 && (!best || c->x > best->x)) best = c;
    }
    return best ? best->label : nullptr;
}

static void dialog_button_cb(Fl_Widget* wgt, void* data) {
    long id = (long)data;
    if (g_event_cb) g_event_cb(FLTK_EVT_MENU_CMD, (int)id, 0);
    /* Close the dialog window after a button click */
    if (g_dialog) {
        g_dialog->hide();
        delete g_dialog;
        g_dialog = nullptr;
    }
    restore_dialog_focus();
    (void)wgt;
}

/* Guest-dialog keys the web dialog already answers (app.js onkeydown +
   dismissDialog): Enter runs the BS_DEFPUSHBUTTON, Escape reports
   IDCANCEL (2). Without them a keyboard user in this dialog can neither
   confirm from a text field nor dismiss: the close box only hides the
   window, so the guest waits forever (WCAG 2.1.1). Enter in a multiline
   field still inserts the newline; Esc only reports, never hides. */
static Fl_Button* g_dialog_default = nullptr;
static int dialog_handle_key(int ev) {
    if (ev == FL_KEYDOWN && Fl::event_key() == FL_Enter) {
        Fl_Input* in = Fl::focus() ? dynamic_cast<Fl_Input*>(Fl::focus()) : nullptr;
        if (in && in->type() == FL_MULTILINE_INPUT) return 0;
        if (g_dialog_default && g_dialog_default->visible() && g_dialog_default->active()) {
            g_dialog_default->do_callback();
            return 1;
        }
        return 0;
    }
    if (ev == FL_KEYDOWN && Fl::event_key() == FL_Escape) {
        if (g_event_cb) g_event_cb(FLTK_EVT_MENU_CMD, 2, 0);
        return 1;
    }
    return 0;
}

class ZineDialogWindow : public Fl_Window {
public:
    ZineDialogWindow(int w, int h, const char* t) : Fl_Window(w, h, t) {}
    int handle(int ev) override;

    /* Out-of-line vtable anchor, as ZineWindow's: without a key function
       the isolated check-cxx object build emits the vtable in every TU. */
    ~ZineDialogWindow() override;
};
// Key function out of line, as ZineHostWindow above (-Wweak-vtables).
int ZineDialogWindow::handle(int ev) {
    if (dialog_handle_key(ev)) return 1;
    // The close box is a dismissal too: report IDCANCEL like Escape
    // instead of letting FLTK hide the window while the guest stays
    // blocked (WCAG 2.1.1). The guest answers by closing the dialog,
    // which fltk_close_dialog deletes and refocuses.
    if (ev == FL_CLOSE) {
        if (g_event_cb) g_event_cb(FLTK_EVT_MENU_CMD, 2, 0);
        return 1;
    }
    return Fl_Window::handle(ev);
}

ZineDialogWindow::~ZineDialogWindow() = default;

void fltk_show_dialog(const char* title, int cx, int cy) {
    g_dlg_caption_count = 0;
    save_dialog_focus();
    if (g_dialog) { delete g_dialog; g_dialog = nullptr; }
    g_dialog_default = nullptr;
    g_dialog = new ZineDialogWindow(dlgToPx((float)cx, DLG_SCALE_X), dlgToPx((float)cy, DLG_SCALE_Y), title);
    g_dialog->begin();
}

void fltk_add_dialog_item(const char* cls, int id, int x, int y, int cx, int cy,
                          const char* text, unsigned style) {
    if (!g_dialog) return;
    int px = dlgToPx((float)x, DLG_SCALE_X);
    int py = dlgToPx((float)y, DLG_SCALE_Y);
    int pw = dlgToPx((float)cx, DLG_SCALE_X);
    int ph = dlgToPx((float)cy, DLG_SCALE_Y);
    if (pw < 1) pw = 1;
    if (ph < 1) ph = 1;

    char label[512];
    strip_accel(label, text ? text : "", sizeof(label));

    if (cls && strstr(cls, "Button")) {
        Fl_Button* b = new Fl_Button(px, py, pw, ph, label[0] ? label : nullptr);
        era_text(b);
        /* Raised face like .win2k-button, as era_button spells for host
           pushbuttons; the guest dialog twin wore stock FLTK grey. */
        b->box(FL_UP_BOX);
        b->color(sys_face());
        b->labelcolor(FL_BLACK);
        b->callback(dialog_button_cb, (void*)(intptr_t)id);
        /* BS_DEFPUSHBUTTON (style & 0xF == 1): the Enter key runs it and
           initial focus lands on it, as the web dialog does (WCAG 2.1.1,
           2.4.3). First default wins; the guest marks one. */
        if ((style & 0xF) == 1 && !g_dialog_default) {
            g_dialog_default = b;
        }
    } else if (cls && strstr(cls, "Edit")) {
        Fl_Input* in = new Fl_Input(px, py, pw, ph);
        era_input(in);
        if (label[0]) in->value(label);
        /* FLTK exposes the tooltip as the widget's AT name; name the field
           from the Static caption beside it when the guest drew one, so a
           screen reader says what the field edits instead of bare "edit"
           (WCAG 4.1.2) — the font/print fields avoid the same trap. */
        const char* cap = dlg_caption_for(x, y);
        in->tooltip(cap ? cap : "Text input");
    } else if (cls && strstr(cls, "ComboBox")) {
        Fl_Input* in = new Fl_Input(px, py, pw, ph);
        era_input(in);
        if (label[0]) in->value(label);
        const char* cap = dlg_caption_for(x, y);
        in->tooltip(cap ? cap : "Text input");
    } else if (cls && strstr(cls, "ListBox")) {
        Fl_Hold_Browser* lb = new Fl_Hold_Browser(px, py, pw, ph);
        era_browser(lb);
        /* The control's own text is its value in the sibling Edit branch;
           for a list it is unused, so name it from the caption the guest
           sent, with the generic fallback (WCAG 4.1.2). */
        const char* cap = dlg_caption_for(x, y);
        lb->tooltip(cap ? cap : (label[0] ? label : "List"));
        lb->callback([](Fl_Widget* wgt, void* data) {
            if (g_event_cb) g_event_cb(FLTK_EVT_MENU_CMD, (int)(intptr_t)data, 0);
            (void)wgt;
        }, (void*)(intptr_t)id);
    } else if (cls && strstr(cls, "Static")) {
        if (label[0] && g_dlg_caption_count < 64) {
            DlgCaption* c = &g_dlg_captions[g_dlg_caption_count++];
            c->x = x; c->y = y;
            strncpy(c->label, label, sizeof(c->label) - 1);
            c->label[sizeof(c->label) - 1] = 0;
        }
        Fl_Box* bx = new Fl_Box(px, py, pw, ph, label[0] ? label : nullptr);
        era_text(bx);
        bx->box(FL_FLAT_BOX);
        bx->align(FL_ALIGN_LEFT | FL_ALIGN_INSIDE | FL_ALIGN_CLIP);
    } else {
        Fl_Box* bx = new Fl_Box(px, py, pw, ph, label[0] ? label : nullptr);
        era_text(bx);
        bx->box(FL_FLAT_BOX);
        bx->align(FL_ALIGN_LEFT | FL_ALIGN_INSIDE | FL_ALIGN_CLIP);
    }
}

void fltk_finish_dialog(void) {
    if (!g_dialog) return;
    g_dialog->end();
    g_dialog->set_modal();
    g_dialog->show();
    g_dialog->redraw();
    /* A modal dialog that never takes focus leaves a keyboard user
       outside it: Tab starts from the main window behind it (WCAG 2.4.3).
       Land on the default button when the guest marked one, else the
       first focusable child, as the web dialog does. */
    if (g_dialog_default && g_dialog_default->visible() && g_dialog_default->active()) {
        g_dialog_default->take_focus();
        return;
    }
    for (int i = 0; i < g_dialog->children(); i++) {
        Fl_Widget* child = g_dialog->child(i);
        if (child && child->visible() && child->active()) {
            child->take_focus();
            break;
        }
    }
}

void fltk_close_dialog(void) {
    if (g_dialog) {
        g_dialog->hide();
        delete g_dialog;
        g_dialog = nullptr;
    }
    restore_dialog_focus();
}

/* ─────────────────────────────── clipboard + icon */

void fltk_set_clipboard(const char* text) {
    if (text) Fl::copy(text, (int)strlen(text), 1);
}

void fltk_set_icon(const unsigned char* png, int len) {
    if (!g_window || !png || len <= 0) return;
    Fl_PNG_Image* img = new Fl_PNG_Image("zine-icon", png, len);
    if (img && img->w() > 0) {
        g_window->icon(img);
        g_window->redraw();
    }
}

/* ─────────────────────────────── file dialog */

#include <FL/Fl_Native_File_Chooser.H>

static fltk_file_cb g_file_cb = nullptr;

void fltk_set_file_callback(fltk_file_cb cb) {
    g_file_cb = cb;
}

/* Minimal filter parsing: "Text\0*.txt\0All\0*.*\0\0" -> "Text (*.txt)" */
static void parse_filters(const char* raw, char* out, size_t cap) {
    out[0] = 0;
    if (!raw || !raw[0]) return;
    size_t o = 0;
    size_t i = 0;
    int first = 1;
    while (raw[i] && o + 1 < cap) {
        if (raw[i] == 0) {
            /* end of a (name, pattern) pair; skip pattern, append name */
            i += 1;
            while (raw[i] && o + 1 < cap) i += 1; /* skip pattern */
            if (first) first = 0; else if (o + 1 < cap) out[o++] = '\t';
            continue;
        }
        out[o++] = raw[i];
        i += 1;
    }
    out[o] = 0;
}

void fltk_open_file_dialog(const char* filters, int is_save) {
    Fl_Native_File_Chooser nc(is_save ? Fl_Native_File_Chooser::BROWSE_SAVE_FILE
                                      : Fl_Native_File_Chooser::BROWSE_FILE);
    nc.title(is_save ? "Save As" : "Open");
    char filter_buf[512];
    parse_filters(filters, filter_buf, sizeof(filter_buf));
    if (filter_buf[0]) nc.filter(filter_buf);

    int rc = nc.show();
    if (g_file_cb) {
        if (rc == 0 && nc.filename() && nc.filename()[0]) {
            g_file_cb(nc.filename(), 0);
        } else {
            g_file_cb("", 1);
        }
    }
}

/* ─────────────────────────────── font dialog */

#include <FL/Fl_Choice.H>
#include <FL/Fl_Input.H>
#include <FL/Fl_Check_Button.H>
#include <FL/Fl_Button.H>
#include <vector>
#include <string>

static fltk_font_cb g_font_cb = nullptr;

void fltk_set_font_callback(fltk_font_cb cb) {
    g_font_cb = cb;
}

static Fl_Choice*       g_font_choice = nullptr;
static Fl_Input*        g_font_size   = nullptr;
static Fl_Check_Button* g_font_bold   = nullptr;
static Fl_Check_Button* g_font_italic = nullptr;
static Fl_Box*          g_font_preview = nullptr;
static Fl_Box*          g_font_error = nullptr;
static std::vector<std::string>* g_font_names = nullptr;

/* Whole-field size parse for the preview and OK: atoi turned "abc" into
   size 10 and closed the dialog over it, so a typo silently chose a
   different size than typed. Returns false on junk / out of range. */
static bool parse_font_size(int* out) {
    if (!g_font_size) { *out = 10; return true; }
    const char* s = g_font_size->value() ? g_font_size->value() : "";
    while (*s == ' ' || *s == '\t') s++;
    if (!*s) return false;
    char* end = nullptr;
    long v = strtol(s, &end, 10);
    if (end == s) return false;
    while (*end == ' ' || *end == '\t') end++;
    if (*end != '\0' || v < 1 || v > 72) return false;
    *out = (int)v;
    return true;
}

/* Defined below beside the print dialog; the font dialog validates its
   size field the same way (see font_ok_cb). */
static bool parse_int_field(Fl_Input* in, int lo, int hi, int* out);
static bool refocus_bad_field(Fl_Input* in);

static void update_font_preview() {
    if (!g_font_preview) return;
    int idx = g_font_choice ? g_font_choice->value() : 0;
    g_font_preview->labelfont((Fl_Font)(idx >= 0 ? idx : 0));
    int sz = 10;
    if (parse_font_size(&sz)) {
        g_font_preview->labelsize(sz);
        if (g_font_error) g_font_error->label("");
    }
    g_font_preview->redraw();
}

static void font_change_cb(Fl_Widget*, void*) {
    update_font_preview();
}

static void font_ok_cb(Fl_Widget* w, void*) {
    /* A non-numeric size used to atoi to 0 and silently clamp to 10,
       closing as if accepted (the web twin now flags the field instead).
       Keep the dialog open on the bad field, like the print twin. */
    int parsed_sz = 0;
    if (!parse_int_field(g_font_size, 1, 72, &parsed_sz)) {
        /* Keep the dialog open and name the fix in place, as the web twin
           does inline: closing over a silently-defaulted size told the
           user a size they never chose. */
        if (g_font_error) {
            g_font_error->label("Enter a size from 1 to 72.");
            g_font_error->redraw();
        }
        refocus_bad_field(g_font_size);
        return;
    }
    int idx = g_font_choice ? g_font_choice->value() : -1;
    const char* nm = (idx >= 0 && g_font_names) ? (*g_font_names)[idx].c_str() : "MS Sans Serif";
    int sz = parsed_sz;
    if (g_font_error) g_font_error->label("");
    if (g_font_cb) g_font_cb(nm, sz,
                             (g_font_bold && g_font_bold->value()) ? 1 : 0,
                             (g_font_italic && g_font_italic->value()) ? 1 : 0, 0);
    if (w->window()) w->window()->hide();
    restore_dialog_focus();
}

static void font_cancel_cb(Fl_Widget* w, void*) {
    if (g_font_cb) g_font_cb("", 0, 0, 0, 1);
    if (w->window()) w->window()->hide();
    restore_dialog_focus();
}

void fltk_open_font_dialog(const char* face, int size, int bold, int italic) {
    static Fl_Window* fw = nullptr;
    save_dialog_focus();
    if (fw) { delete fw; fw = nullptr; }
    if (!g_font_names) g_font_names = new std::vector<std::string>();
    g_font_names->clear();

    int nfonts = Fl::set_fonts();
    for (int i = 0; i < nfonts; i++) {
        const char* nm = Fl::get_font_name((Fl_Font)i);
        if (nm && nm[0]) g_font_names->push_back(nm);
    }

    g_host_default = nullptr;
    g_host_cancel = nullptr;
    fw = new ZineHostWindow(430, 300, "Choose Font");
    fw->color(sys_face());
    add_host_accent(fw);
    g_font_choice = new Fl_Choice(50, 25, 250, 25);
    era_choice(g_font_choice);
    g_font_choice->tooltip("Font");
    for (size_t i = 0; i < g_font_names->size(); i++) {
        g_font_choice->add((*g_font_names)[i].c_str());
    }
    int preselect = 0;
    if (face && face[0]) {
        for (size_t i = 0; i < g_font_names->size(); i++) {
            if (strcmp((*g_font_names)[i].c_str(), face) == 0) { preselect = (int)i; break; }
        }
    }
    g_font_choice->value(preselect);

    g_font_size = new Fl_Input(330, 25, 60, 25);
    era_input(g_font_size);
    /* FLTK has no ATK name separate from label/tooltip: an unlabeled field
       is announced by its value alone. Name the size field the way the
       choice above is named, or a screen reader never says what it edits. */
    g_font_size->tooltip("Size");
    char sizebuf[16];
    snprintf(sizebuf, sizeof(sizebuf), "%d", size >= 1 ? size : 10);
    g_font_size->value(sizebuf);

    g_font_bold = new Fl_Check_Button(50, 65, 120, 25, "Bold");
    era_text(g_font_bold);
    g_font_bold->value(bold ? 1 : 0);
    g_font_italic = new Fl_Check_Button(180, 65, 120, 25, "Italic");
    era_text(g_font_italic);
    g_font_italic->value(italic ? 1 : 0);

    /* Sunken white well like .fontdlg-preview (sys-window under a sunk
       border), not the engraved frame FL_FRAME_BOX aliases. */
    g_font_preview = new Fl_Box(FL_DOWN_BOX, 50, 100, 340, 90, "AaBbYyZz 0123456789");
    g_font_preview->color(FL_WHITE);
    g_font_preview->labelcolor(FL_BLACK);
    g_font_preview->align(FL_ALIGN_INSIDE | FL_ALIGN_CENTER);

    /* Inline size error slot, hidden until OK is pressed with a bad size:
       the same named-fix-in-place pattern as the web font dialog. */
    g_font_error = new Fl_Box(FL_NO_BOX, 50, 195, 340, 18, "");
    g_font_error->align(FL_ALIGN_INSIDE | FL_ALIGN_LEFT | FL_ALIGN_TOP);
    g_font_error->labelcolor(sys_error());
    g_font_error->labelsize(11);

    Fl_Button* ok = new Fl_Button(240, 260, 70, 26, "OK");
    era_button(ok);
    Fl_Button* cancel = new Fl_Button(320, 260, 70, 26, "Cancel");
    era_button(cancel);
    ok->callback(font_ok_cb);
    cancel->callback(font_cancel_cb);
    // Enter/Escape/close-box answer OK/Cancel (host_dialog_key), as the web twin's default button and dismissDialog do.
    g_host_default = ok;
    g_host_cancel = cancel;
    g_font_choice->callback(font_change_cb);
    g_font_size->callback(font_change_cb);
    g_font_bold->callback(font_change_cb);
    g_font_italic->callback(font_change_cb);

    update_font_preview();

    fw->end();
    fw->set_modal();
    fw->show();
    /* The first control takes focus, as on the web path: opening a modal
       dialog with focus still on the hidden guest window leaves a keyboard
       user tabbing through the window behind it. */
    if (g_font_choice) g_font_choice->take_focus();
    Fl::check();
}

/* ─────────────────────────────── edit / rich-edit control */

#include <FL/Fl_Input.H>
#include <FL/Fl_Multiline_Input.H>

static Fl_Input* g_edit_input = nullptr;
static fltk_edit_text_cb g_edit_text_cb = nullptr;
static bool g_edit_guest_change = false;

void fltk_set_edit_text_callback(fltk_edit_text_cb cb) {
    g_edit_text_cb = cb;
}

/* User-typing callback: syncs the widget text back to the guest buffer
 * (mirrors the web textarea's edit_text message). Guest-driven updates set
 * g_edit_guest_change so they don't echo back. */
static void edit_input_cb(Fl_Widget* w, void*) {
    if (g_edit_guest_change) return;
    Fl_Input* inp = (Fl_Input*)w;
    if (g_edit_text_cb && inp) g_edit_text_cb(inp->value());
}

void fltk_edit_show(int multiline) {
    if (g_edit_input) { delete g_edit_input; g_edit_input = nullptr; }
    if (multiline) {
        g_edit_input = new Fl_Multiline_Input(10, 10, 100, 40);
    } else {
        g_edit_input = new Fl_Input(10, 10, 100, 25);
    }
    g_edit_input->textfont(FL_COURIER);
    /* The web #edit-control default is --font-mono at 13px (win2k.css);
       FLTK's default 14 read larger beside it. A guest set_edit_font
       still overrides face and size where it arrives. */
    g_edit_input->textsize(13);
    /* The well colours era_input spells, kept here because the mono
       face/size above differ from era_input's Helvetica 11: sunk white,
       black text/caret, navy ::selection selection. */
    g_edit_input->box(FL_DOWN_BOX);
    g_edit_input->color(FL_WHITE);
    g_edit_input->textcolor(FL_BLACK);
    g_edit_input->cursor_color(FL_BLACK);
    g_edit_input->selection_color(sys_sel());
    /* Matches the web textarea's aria-label; without it the native editor
       is announced as a bare edit box (WCAG 4.1.2). */
    g_edit_input->tooltip("Text editor");
    g_edit_input->callback(edit_input_cb);
    g_edit_input->when(FL_WHEN_CHANGED);
    g_edit_input->show();
    if (g_window) g_window->redraw();
}

void fltk_edit_resize(int x, int y, int w, int h) {
    if (g_edit_input) { g_edit_input->resize(x, y, w, h); g_edit_input->redraw(); }
}

void fltk_edit_set_text(const char* text) {
    if (!g_edit_input) return;
    g_edit_guest_change = true;
    g_edit_input->value(text ? text : "");
    g_edit_guest_change = false;
}

/* Normalized selection [b, e): Fl_Input selection is between insert_position()
 * and mark(); return b <= e ordered. */
static void edit_norm_sel(int* b, int* e) {
    int pos = g_edit_input->insert_position();
    int mk = g_edit_input->mark();
    *b = pos < mk ? pos : mk;
    *e = pos < mk ? mk : pos;
}

void fltk_edit_set_sel(int start, int end) {
    if (!g_edit_input) return;
    int len = (int)strlen(g_edit_input->value());
    if (start < 0) start = 0;
    if (end < 0 || end > len) end = len;
    if (start > len) start = len;
    g_edit_guest_change = true;
    g_edit_input->insert_position(end);
    g_edit_input->mark(start);
    g_edit_guest_change = false;
}

void fltk_edit_replace_sel(const char* text) {
    if (!g_edit_input) return;
    int b, e;
    edit_norm_sel(&b, &e);
    const char* cur = g_edit_input->value();
    int len = (int)strlen(cur);
    int n = text ? (int)strlen(text) : 0;
    char* tmp = (char*)malloc((size_t)len - (e - b) + n + 1);
    if (!tmp) return;
    memcpy(tmp, cur, (size_t)b);
    if (text && n > 0) memcpy(tmp + b, text, (size_t)n);
    memcpy(tmp + b + n, cur + e, (size_t)(len - e));
    tmp[(size_t)len - (e - b) + n] = 0;
    g_edit_guest_change = true;
    g_edit_input->value(tmp);
    g_edit_input->insert_position(b + n);
    g_edit_input->mark(b + n);
    g_edit_guest_change = false;
    free(tmp);
}

/* Byte offset of the start of the last grapheme cluster ending at `end`
 * in UTF-8 text `s[0..len]`: one code point, extended back over a ZWJ
 * join. Mirrors text_utils.prevGraphemeStart for the combining case;
 * the full cluster rules live there. */
static int edit_prev_cluster_start(const char* s, int end) {
    if (end <= 0) return 0;
    int i = end - 1;
    while (i > 0 && ((unsigned char)s[i] & 0xC0) == 0x80) i -= 1;
    /* ZWJ (E2 80 8D) before this code point joins it to the previous one:
     * extend the deletion over the ZWJ and its base character. */
    if (i >= 3 && (unsigned char)s[i - 3] == 0xE2 &&
        (unsigned char)s[i - 2] == 0x80 && (unsigned char)s[i - 1] == 0x8D) {
        int j = i - 4;
        while (j > 0 && ((unsigned char)s[j] & 0xC0) == 0x80) j -= 1;
        return j;
    }
    return i;
}

void fltk_edit_insert_char(unsigned ch) {
    if (!g_edit_input) return;
    char utf8[4];
    int n = 0;
    if (ch < 0x80) {
        utf8[0] = (char)ch; n = 1;
    } else if (ch < 0x800) {
        utf8[0] = (char)(0xC0 | (ch >> 6));
        utf8[1] = (char)(0x80 | (ch & 0x3F)); n = 2;
    } else if (ch < 0x10000) {
        utf8[0] = (char)(0xE0 | (ch >> 12));
        utf8[1] = (char)(0x80 | ((ch >> 6) & 0x3F));
        utf8[2] = (char)(0x80 | (ch & 0x3F)); n = 3;
    } else if (ch <= 0x10FFFF) {
        /* Astral code point: four bytes. The three-byte branch alone
         * truncated the lead byte and handed the field garbage. */
        utf8[0] = (char)(0xF0 | (ch >> 18));
        utf8[1] = (char)(0x80 | ((ch >> 12) & 0x3F));
        utf8[2] = (char)(0x80 | ((ch >> 6) & 0x3F));
        utf8[3] = (char)(0x80 | (ch & 0x3F)); n = 4;
    } else {
        return; /* beyond the Unicode range */
    }
    if (ch == 0x08) { /* backspace: delete the cluster before the cursor */
        int b, e;
        edit_norm_sel(&b, &e);
        if (b == e && b > 0) b = edit_prev_cluster_start(g_edit_input->value(), b);
        g_edit_guest_change = true;
        g_edit_input->replace(b, e, "");
        g_edit_input->insert_position(b);
        g_edit_input->mark(b);
        g_edit_guest_change = false;
        return;
    }
    if (ch < 0x20 && ch != '\t') return;
    g_edit_guest_change = true;
    g_edit_input->insert(utf8, n);
    g_edit_guest_change = false;
}

void fltk_edit_undo(void) {
    /* Fl_Input has no undo; no-op */
}

void fltk_edit_scroll_caret(void) {
    if (g_edit_input) g_edit_input->insert_position(g_edit_input->insert_position());
}

/* Guest font for the edit control (web set_edit_font twin). Face lookup
 * scans Fl::set_fonts() like the font dialog (fltk_open_font_dialog);
 * an unknown face keeps the current family, matching the web handler's
 * monospace fallback rather than silently switching to a default. Bold
 * and italic ride FL_BOLD/FL_ITALIC bits on the family base index, the
 * same offsets the preview dialog spells as FL_HELVETICA_BOLD etc. */
void fltk_edit_set_font(const char* face, int size, int bold, int italic) {
    if (!g_edit_input) return;
    Fl_Font font = g_edit_input->textfont();
    int base = (int)font & ~3;
    if (face && face[0]) {
        int nfonts = Fl::set_fonts();
        int found = -1;
        for (int i = 0; i < nfonts; i++) {
            const char* nm = Fl::get_font_name((Fl_Font)i);
            if (nm && strcmp(nm, face) == 0) { found = i; break; }
        }
        if (found >= 0) base = found & ~3;
    }
    int idx = base;
    if (bold) idx |= 1;
    if (italic) idx |= 2;
    g_edit_input->textfont((Fl_Font)idx);
    if (size > 0) g_edit_input->textsize(size);
    g_edit_input->redraw();
}

/* ─────────────────────────────── print dialog */

static fltk_print_cb g_print_cb = nullptr;

void fltk_set_print_callback(fltk_print_cb cb) {
    g_print_cb = cb;
}

static Fl_Input* g_print_from = nullptr;
static Fl_Input* g_print_to = nullptr;
static Fl_Input* g_print_copies = nullptr;
static Fl_Box* g_print_error = nullptr;

/* Parse a whole field, not atoi's leading digits: "abc" must not become
   page 1 and "2x" must not become page 2 with the dialog closing over it.
   Defined ahead of the font dialog (its size field validates the same
   way), not beside its first print-dialog caller. */
static bool parse_int_field(Fl_Input* in, int lo, int hi, int* out) {
    if (!in) return false;
    const char* s = in->value() ? in->value() : "";
    /* Skip leading space, require at least one digit, reject trailing junk. */
    while (*s == ' ' || *s == '\t') s++;
    if (!*s) return false;
    char* end = nullptr;
    long v = strtol(s, &end, 10);
    if (end == s) return false;
    while (*end == ' ' || *end == '\t') end++;
    if (*end != '\0' || v < lo || v > hi) return false;
    *out = (int)v;
    return true;
}
static bool refocus_bad_field(Fl_Input* in) {
    if (!in) return true;
    in->take_focus();
    in->insert_position(0);
    return false;
}
/* Inline-error helper: name the fix in place, matching the web print
   dialog, instead of a bare refocus that reads as a dead Print button. */
static void show_field_error(Fl_Box* err, const char* msg, Fl_Input* bad) {
    if (err) { err->label(msg); err->redraw(); }
    refocus_bad_field(bad);
}
static void print_ok_cb(Fl_Widget* w, void*) {
    int from, to, copies;
    if (!parse_int_field(g_print_from, 1, 99999, &from)) { show_field_error(g_print_error, "Enter a number for From.", g_print_from); return; }
    if (!parse_int_field(g_print_to, 1, 99999, &to)) { show_field_error(g_print_error, "Enter a number for To.", g_print_to); return; }
    if (to < from) { show_field_error(g_print_error, "The \"To\" page cannot be before the \"From\" page.", g_print_to); return; }
    if (!parse_int_field(g_print_copies, 1, 999, &copies)) { show_field_error(g_print_error, "Enter a number for Copies.", g_print_copies); return; }
    if (g_print_cb) g_print_cb(from, to, copies, 0);
    if (w->window()) w->window()->hide();
    restore_dialog_focus();
}

static void print_cancel_cb(Fl_Widget* w, void*) {
    if (g_print_cb) g_print_cb(0, 0, 0, 1);
    if (w->window()) w->window()->hide();
    restore_dialog_focus();
}

void fltk_open_print_dialog(int from_page, int to_page, int min_page, int max_page, int copies) {
    static Fl_Window* pw = nullptr;
    save_dialog_focus();
    if (pw) { delete pw; pw = nullptr; }
    if (copies < 1) copies = 1;
    if (from_page < min_page) from_page = min_page;
    if (to_page < from_page) to_page = from_page;
    if (to_page > max_page) to_page = max_page;

    g_host_default = nullptr;
    g_host_cancel = nullptr;
    pw = new ZineHostWindow(300, 168, "Print");
    pw->color(sys_face());
    add_host_accent(pw);
    Fl_Box* range_label = new Fl_Box(FL_NO_BOX, 10, 12, 60, 25, "Pages:");
    era_text(range_label);
    range_label->align(FL_ALIGN_RIGHT | FL_ALIGN_INSIDE);
    g_print_from = new Fl_Input(80, 12, 40, 25);
    era_input(g_print_from);
    /* The neighboring Fl_Box labels are decoration, not associations: name
       each field so a screen reader says what it edits (WCAG 4.1.2). */
    g_print_from->tooltip("From page");
    g_print_to = new Fl_Input(140, 12, 40, 25);
    era_input(g_print_to);
    g_print_to->tooltip("To page");
    Fl_Box* dash = new Fl_Box(FL_NO_BOX, 122, 12, 16, 25, "-");
    era_text(dash);
    dash->align(FL_ALIGN_INSIDE | FL_ALIGN_CENTER);
    char buf[16];
    snprintf(buf, sizeof(buf), "%d", from_page);
    g_print_from->value(buf);
    snprintf(buf, sizeof(buf), "%d", to_page);
    g_print_to->value(buf);

    Fl_Box* copies_label = new Fl_Box(FL_NO_BOX, 10, 50, 60, 25, "Copies:");
    era_text(copies_label);
    copies_label->align(FL_ALIGN_RIGHT | FL_ALIGN_INSIDE);
    g_print_copies = new Fl_Input(80, 50, 40, 25);
    era_input(g_print_copies);
    g_print_copies->tooltip("Copies");
    snprintf(buf, sizeof(buf), "%d", copies);
    g_print_copies->value(buf);

    g_print_error = new Fl_Box(FL_NO_BOX, 10, 82, 280, 16, "");
    g_print_error->align(FL_ALIGN_INSIDE | FL_ALIGN_LEFT | FL_ALIGN_TOP);
    g_print_error->labelcolor(sys_error());
    g_print_error->labelsize(11);

    Fl_Button* ok = new Fl_Button(110, 122, 80, 26, "Print");
    era_button(ok);
    Fl_Button* cancel = new Fl_Button(200, 122, 80, 26, "Cancel");
    era_button(cancel);
    ok->callback(print_ok_cb);
    cancel->callback(print_cancel_cb);
    // Enter/Escape/close-box answer Print/Cancel (host_dialog_key), as the web twin's default button and dismissDialog do.
    g_host_default = ok;
    g_host_cancel = cancel;

    pw->end();
    pw->set_modal();
    pw->show();
    if (g_print_from) g_print_from->take_focus();
    Fl::check();
}

/* ─────────────────────────────── find / replace dialog (modeless) */

#include <FL/Fl_Round_Button.H>

static fltk_find_cb g_find_cb = nullptr;

void fltk_set_find_callback(fltk_find_cb cb) {
    g_find_cb = cb;
}

static Fl_Input* g_find_input = nullptr;
static Fl_Input* g_repl_input = nullptr;
static Fl_Check_Button* g_find_match = nullptr;
static Fl_Round_Button* g_find_down = nullptr;
static Fl_Round_Button* g_find_up = nullptr;
static Fl_Box* g_find_error = nullptr;

static void find_emit(const char* action) {
    /* Empty search: keep the dialog open and name it inline, instead of
       posting a no-op the user cannot distinguish from a failed search.
       The bare refocus this replaced said nothing; the web twin already
       shows "Type text to find." Close always passes. */
    const char* find_text_pre = g_find_input ? g_find_input->value() : "";
    if (strcmp(action, "close") != 0 && !(find_text_pre && find_text_pre[0])) {
        show_field_error(g_find_error, "Type text to find.", g_find_input);
        return;
    }
    if (g_find_error) { g_find_error->label(""); g_find_error->redraw(); }
    if (g_find_cb) {
        const char* find_text = g_find_input ? g_find_input->value() : "";
        const char* repl_text = g_repl_input ? g_repl_input->value() : "";
        g_find_cb(action, find_text, repl_text,
                  (g_find_match && g_find_match->value()) ? 1 : 0,
                  (g_find_up && g_find_up->value()) ? 0 : 1);
    }
}

static void find_next_cb(Fl_Widget*, void*) { find_emit("find_next"); }
static void find_replace_cb(Fl_Widget*, void*) { find_emit("replace"); }
static void find_replace_all_cb(Fl_Widget*, void*) { find_emit("replace_all"); }
static void find_close_cb(Fl_Widget*, void*) { find_emit("close"); }

static Fl_Window* g_find_window = nullptr;

void fltk_close_find_dialog(void) {
    if (g_find_window) {
        g_find_window->hide();
        delete g_find_window;
        g_find_window = nullptr;
        g_find_input = nullptr;
        g_repl_input = nullptr;
        g_find_match = nullptr;
        g_find_down = nullptr;
        g_find_up = nullptr;
        g_find_error = nullptr;
    }
}

static void find_input_changed_cb(Fl_Widget*, void*) {
    if (g_find_error) { g_find_error->label(""); g_find_error->redraw(); }
}

void fltk_open_find_dialog(const char* find_text, const char* replace_text, int is_replace) {
    if (g_find_window) { delete g_find_window; g_find_window = nullptr; }
    Fl_Window* fw = nullptr;
    const int W = 360;
    const int H = is_replace ? 208 : 148;
    g_host_default = nullptr;
    g_host_cancel = nullptr;
    fw = new ZineHostWindow(W, H, is_replace ? "Replace" : "Find");
    fw->color(sys_face());
    add_host_accent(fw);

    Fl_Box* fl = new Fl_Box(FL_NO_BOX, 10, 14, 60, 25, "Find:");
    era_text(fl);
    fl->align(FL_ALIGN_RIGHT | FL_ALIGN_INSIDE);
    g_find_input = new Fl_Input(80, 14, 250, 25);
    era_input(g_find_input);
    g_find_input->tooltip("Find what");
    g_find_input->value(find_text ? find_text : "");
    g_find_input->callback(find_input_changed_cb);
    /* Inline error slot under the field, as the web find twin: an empty
       search says "Type text to find." here instead of doing nothing. */
    g_find_error = new Fl_Box(FL_NO_BOX, 80, 40, 250, 16, "");
    g_find_error->align(FL_ALIGN_INSIDE | FL_ALIGN_LEFT | FL_ALIGN_TOP);
    g_find_error->labelcolor(sys_error());
    g_find_error->labelsize(11);

    int y = 58;
    if (is_replace) {
        Fl_Box* rl = new Fl_Box(FL_NO_BOX, 10, y, 60, 25, "Replace:");
        era_text(rl);
        rl->align(FL_ALIGN_RIGHT | FL_ALIGN_INSIDE);
        g_repl_input = new Fl_Input(80, y, 250, 25);
        era_input(g_repl_input);
        g_repl_input->tooltip("Replace with");
        g_repl_input->value(replace_text ? replace_text : "");
        y += 34;
    } else {
        g_repl_input = nullptr;
    }

    g_find_match = new Fl_Check_Button(80, y, 120, 22, "Match case");
    era_text(g_find_match);
    g_find_down = new Fl_Round_Button(210, y, 60, 22, "Down");
    era_text(g_find_down);
    g_find_up = new Fl_Round_Button(270, y, 60, 22, "Up");
    era_text(g_find_up);
    g_find_down->value(1);
    g_find_down->type(FL_RADIO_BUTTON);
    g_find_up->type(FL_RADIO_BUTTON);

    int by = H - 40;
    if (is_replace) {
        Fl_Button* rb = new Fl_Button(10, by, 90, 26, "Replace");
        era_button(rb);
        Fl_Button* ra = new Fl_Button(105, by, 100, 26, "Replace All");
        era_button(ra);
        Fl_Button* fn = new Fl_Button(210, by, 80, 26, "Find Next");
        era_button(fn);
        Fl_Button* cl = new Fl_Button(295, by, 55, 26, "Close");
        era_button(cl);
        rb->callback(find_replace_cb);
        ra->callback(find_replace_all_cb);
        fn->callback(find_next_cb);
        cl->callback(find_close_cb);
        // Enter finds next; Escape/close-box close (host_dialog_key), as the web twin's default Find Next button and dismissDialog do. Close is the cancel slot: it reports "close" to the guest.
        g_host_default = fn;
        g_host_cancel = cl;
    } else {
        Fl_Button* fn = new Fl_Button(210, by, 80, 26, "Find Next");
        era_button(fn);
        Fl_Button* cl = new Fl_Button(295, by, 55, 26, "Close");
        era_button(cl);
        fn->callback(find_next_cb);
        cl->callback(find_close_cb);
        g_host_default = fn;
        g_host_cancel = cl;
    }

    fw->end();
    g_find_window = fw;
    fw->set_modal();
    fw->show();
    if (g_find_input) g_find_input->take_focus();
    Fl::check();
}

/* ─────────────────────────────── page setup dialog */

static fltk_pagesetup_cb g_pagesetup_cb = nullptr;

void fltk_set_pagesetup_callback(fltk_pagesetup_cb cb) {
    g_pagesetup_cb = cb;
}

static Fl_Input* g_ps_left = nullptr;
static Fl_Input* g_ps_top = nullptr;
static Fl_Input* g_ps_right = nullptr;
static Fl_Input* g_ps_bottom = nullptr;
static Fl_Check_Button* g_ps_landscape = nullptr;
static Fl_Box* g_ps_error = nullptr;

static void ps_ok_cb(Fl_Widget* w, void*) {
    int left, top, right, bottom;
    if (!parse_int_field(g_ps_left, 0, 999999, &left)) { show_field_error(g_ps_error, "Enter a number 0 or more for Left.", g_ps_left); return; }
    if (!parse_int_field(g_ps_top, 0, 999999, &top)) { show_field_error(g_ps_error, "Enter a number 0 or more for Top.", g_ps_top); return; }
    if (!parse_int_field(g_ps_right, 0, 999999, &right)) { show_field_error(g_ps_error, "Enter a number 0 or more for Right.", g_ps_right); return; }
    if (!parse_int_field(g_ps_bottom, 0, 999999, &bottom)) { show_field_error(g_ps_error, "Enter a number 0 or more for Bottom.", g_ps_bottom); return; }
    if (g_pagesetup_cb) {
        g_pagesetup_cb(left, top, right, bottom,
                       8500, 11000,
                       (g_ps_landscape && g_ps_landscape->value()) ? 1 : 0, 0);
    }
    if (w->window()) w->window()->hide();
    restore_dialog_focus();
}

static void ps_cancel_cb(Fl_Widget* w, void*) {
    if (g_pagesetup_cb) g_pagesetup_cb(0, 0, 0, 0, 0, 0, 0, 1);
    if (w->window()) w->window()->hide();
    restore_dialog_focus();
}

void fltk_open_page_setup_dialog(int left, int top, int right, int bottom, int paper_w, int paper_h, int orientation, const char* units) {
    (void)paper_w; (void)paper_h;
    static Fl_Window* pw = nullptr;
    save_dialog_focus();
    if (pw) { delete pw; pw = nullptr; }
    g_host_default = nullptr;
    g_host_cancel = nullptr;
    pw = new ZineHostWindow(320, 228, "Page Setup");
    pw->color(sys_face());
    add_host_accent(pw);

    /* The web twin names the unit ("Margins (0.001 in):"); margins typed
       without it are guesses at the guest's scale. */
    char margin_title[64];
    if (units && units[0]) {
        snprintf(margin_title, sizeof(margin_title), "Margins (%s):", units);
    } else {
        snprintf(margin_title, sizeof(margin_title), "Margins:");
    }
    Fl_Box* mh = new Fl_Box(FL_NO_BOX, 10, 10, 300, 18, margin_title);
    era_text(mh);
    mh->align(FL_ALIGN_LEFT | FL_ALIGN_INSIDE);

    Fl_Box* ll = new Fl_Box(FL_NO_BOX, 10, 34, 60, 25, "Left:");
    era_text(ll);
    ll->align(FL_ALIGN_RIGHT | FL_ALIGN_INSIDE);
    g_ps_left = new Fl_Input(78, 34, 60, 25);
    era_input(g_ps_left);
    g_ps_left->tooltip("Left margin");
    Fl_Box* tl = new Fl_Box(FL_NO_BOX, 150, 34, 60, 25, "Top:");
    era_text(tl);
    tl->align(FL_ALIGN_RIGHT | FL_ALIGN_INSIDE);
    g_ps_top = new Fl_Input(218, 34, 60, 25);
    era_input(g_ps_top);
    g_ps_top->tooltip("Top margin");

    Fl_Box* rl = new Fl_Box(FL_NO_BOX, 10, 66, 60, 25, "Right:");
    era_text(rl);
    rl->align(FL_ALIGN_RIGHT | FL_ALIGN_INSIDE);
    g_ps_right = new Fl_Input(78, 66, 60, 25);
    era_input(g_ps_right);
    g_ps_right->tooltip("Right margin");
    Fl_Box* bl = new Fl_Box(FL_NO_BOX, 150, 66, 60, 25, "Bottom:");
    era_text(bl);
    bl->align(FL_ALIGN_RIGHT | FL_ALIGN_INSIDE);
    g_ps_bottom = new Fl_Input(218, 66, 60, 25);
    era_input(g_ps_bottom);
    g_ps_bottom->tooltip("Bottom margin");

    char buf[16];
    snprintf(buf, sizeof(buf), "%d", left); g_ps_left->value(buf);
    snprintf(buf, sizeof(buf), "%d", top); g_ps_top->value(buf);
    snprintf(buf, sizeof(buf), "%d", right); g_ps_right->value(buf);
    snprintf(buf, sizeof(buf), "%d", bottom); g_ps_bottom->value(buf);

    g_ps_landscape = new Fl_Check_Button(10, 100, 120, 22, "Landscape");
    era_text(g_ps_landscape);
    g_ps_landscape->value(orientation ? 1 : 0);

    /* Inline error slot, as the web page-setup twin: a bad margin names
       the field and the fix here instead of a silent refocus. */
    g_ps_error = new Fl_Box(FL_NO_BOX, 10, 128, 300, 16, "");
    g_ps_error->align(FL_ALIGN_INSIDE | FL_ALIGN_LEFT | FL_ALIGN_TOP);
    g_ps_error->labelcolor(sys_error());
    g_ps_error->labelsize(11);

    Fl_Button* ok = new Fl_Button(110, 183, 80, 26, "OK");
    era_button(ok);
    Fl_Button* cancel = new Fl_Button(200, 183, 80, 26, "Cancel");
    era_button(cancel);
    ok->callback(ps_ok_cb);
    cancel->callback(ps_cancel_cb);
    // Enter/Escape/close-box answer OK/Cancel (host_dialog_key), as the web twin's default button and dismissDialog do.
    g_host_default = ok;
    g_host_cancel = cancel;

    pw->end();
    pw->set_modal();
    pw->show();
    if (g_ps_left) g_ps_left->take_focus();
    Fl::check();
}
