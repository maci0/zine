/*
 * C-callable FLTK 1.4 bridge for fltk_ui.zig. Covers windows, framebuffer
 * blits, the menu bar, dialogs, and threading.
 */

#include <FL/Fl.H>
#include <FL/Fl_Double_Window.H>
#include <FL/Fl_Box.H>
#include <FL/Fl_Button.H>
#include <FL/Fl_Input.H>
#include <FL/Fl_Multiline_Input.H>
#include <FL/Fl_Menu_Bar.H>
#include <FL/Fl_RGB_Image.H>
#include <FL/Fl_Pack.H>
#include <FL/Fl_Scroll.H>
#include <FL/fl_ask.H>
#include <FL/fl_draw.H>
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
static CtrlEntry* g_ctrls = nullptr;
static int g_ctrl_count = 0;
static int g_ctrl_cap = 0;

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
/* FLTK's normal label reads '@' as the start of a drawing symbol and drops the
   text after it; a guest's "user@host" is text. */
static const Fl_Labeltype kPlainLabel = FL_FREE_LABELTYPE;
static void draw_plain_label(const Fl_Label* o, int x, int y, int w, int h, Fl_Align align) {
    fl_font(o->font, o->size);
    fl_color(o->color);
    fl_draw(o->value, x, y, w, h, align, o->image, 0);
}
static void measure_plain_label(const Fl_Label* o, int& w, int& h) {
    fl_font(o->font, o->size);
    fl_measure(o->value, w, h, 0);
}
static void era_text(Fl_Widget* w) {
    w->labeltype(kPlainLabel);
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

/* Opens `win` for children (the caller ends it) and adds the 4px accent slab
 * at the left edge of a host dialog, the FLTK twin of the
 * web host titlebar's inset slab (.win2k-titlebar.host). A flat Fl_Box is
 * the slab itself; guest dialogs never call this. */
static void add_host_accent(Fl_Window* win) {
    win->begin();
    Fl_Box* slab = new Fl_Box(0, 0, 4, win->h());
    slab->box(FL_FLAT_BOX);
    slab->color(zine_accent());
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

/* A keystroke aimed at a host control belongs to that control, not the guest
   -- the web twin's isUiInputTarget guard: forwarding Tab or the arrows from a
   focused spinbutton/listbox/button to the guest leaves focus trapped there
   (WCAG 2.1.1, 2.4.3). Registered guest controls (g_ctrls, filled by
   register_ctrl below) and the menu bar are host chrome; everything else (the
   canvas, the window itself, no focus) keeps the guest path. */
static bool host_control_has_focus(void) {
    const Fl_Widget* f = Fl::focus();
    if (!f) return false;
    const Fl_Widget* parent = f->parent();
    if (g_menubar && (f == g_menubar || parent == g_menubar)) return true;
    for (int i = 0; i < g_ctrl_count; i++) {
        if (g_ctrls[i].widget == f || (parent && g_ctrls[i].widget == parent)) return true;
    }
    return false;
}

static void emit(int type, int param1, int param2) {
    if (g_event_cb) g_event_cb(type, param1, param2);
}

/* Reports a pointer event in canvas coordinates, clamped below the menu bar. */
static void emit_mouse(int type) {
    int y = Fl::event_y() - MENUBAR_H;
    emit(type, Fl::event_x(), y < 0 ? 0 : y);
}

/* ───────────────────────────────────────── custom window */

static void layout_statusbar(void);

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
            case FL_KEYBOARD:
            case FL_KEYUP: {
                if (host_control_has_focus()) break;
                int vk = fltk_key_to_vk(Fl::event_key());
                if (vk) emit(event == FL_KEYUP ? FLTK_EVT_KEY_UP : FLTK_EVT_KEY_DOWN, vk, 0);
                return 1;
            }
            case FL_CLOSE:
                /* Don't actually close — let Zig decide */
                emit(FLTK_EVT_CLOSE, 0, 0);
                return 1;
            /* The menu bar and the controls are children of this window and
               only see what it hands them. A press or a wheel turn they do not
               take is the guest's, as is every move. */
            case FL_PUSH:
                if (Fl_Double_Window::handle(event)) return 1;
                Fl::focus(this);
                emit_mouse(Fl::event_button() == 3 ? FLTK_EVT_RDOWN : FLTK_EVT_LDOWN);
                return 1;
            case FL_RELEASE:
                emit_mouse(Fl::event_button() == 3 ? FLTK_EVT_RUP : FLTK_EVT_LUP);
                return 1;
            case FL_MOVE:
                Fl_Double_Window::handle(event);
                emit_mouse(FLTK_EVT_MOVE);
                return 1;
            case FL_DRAG:
                emit_mouse(FLTK_EVT_MOVE);
                return 1;
            case FL_MOUSEWHEEL: {
                if (Fl_Double_Window::handle(event)) return 1;
                /* Win32: positive delta = wheel away from user (up). FLTK's
                   event_dy is negative when scrolling up. One notch = 120. */
                int dy = Fl::event_dy();
                int delta = (dy < 0) ? 120 : -120;
                emit(FLTK_EVT_WHEEL, delta, 0);
                return 1;
            }
            default:
                break;
        }
        return Fl_Double_Window::handle(event);
    }

    void resize(int x, int y, int w, int h) override {
        /* Without a resizable, FLTK leaves the children where they are: a
           Win32 control moves only when the guest moves it. */
        resizable(nullptr);
        Fl_Double_Window::resize(x, y, w, h);
        resizable(g_canvas);
        /* Re-layout: menubar at top, canvas fills the rest */
        if (g_menubar) g_menubar->resize(0, 0, w, MENUBAR_H);
        if (g_canvas)  g_canvas->resize(0, MENUBAR_H, w, h - MENUBAR_H);
        layout_statusbar();
        emit(FLTK_EVT_RESIZE, w, h - MENUBAR_H);
    }
};

ZineWindow::~ZineWindow() = default;

/* ─────────────────────────────────── public C API impl */

extern "C" {

void fltk_init(int w, int h, const char* title) {
    Fl::lock();   /* enable FLTK multithreading */

    /* Win2K-like color scheme: the same tokens as --sys-face/--sys-window/
     * --sys-text/--sys-sel/--sys-shadow in win2k.css, named once above. */
    Fl::set_color(FL_BACKGROUND_COLOR, sys_face());
    /* RGB values: FL_WHITE here is a palette index and would mean black. */
    Fl::set_color(FL_BACKGROUND2_COLOR, fl_rgb_color(0xFF, 0xFF, 0xFF));
    Fl::set_color(FL_FOREGROUND_COLOR, fl_rgb_color(0, 0, 0));
    Fl::set_color(FL_SELECTION_COLOR, sys_sel());
    /* Disabled text is the inactive color: #808080 is 2.7:1 on the
       face, below the 4.5:1 floor for text (WCAG 1.4.3). #595959 is
       4.6:1, the same value as --sys-gray in win2k.css. */
    Fl::set_color(FL_INACTIVE_COLOR, fl_rgb_color(0x59, 0x59, 0x59));

    Fl::set_labeltype(kPlainLabel, draw_plain_label, measure_plain_label);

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
    /* What shows until the guest paints: the button face, as on the web. */
    g_canvas->color(sys_face());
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
        g_canvas->copy_tooltip(tip);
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
    /* The controls sit on the canvas: redrawing it alone would cover them. */
    if (g_window && g_window->children() > 2) g_window->redraw();
    else if (g_canvas) g_canvas->redraw();
    delete old_image;
}

void fltk_redraw(void) {
    if (g_window) g_window->redraw();
}

/* ───────────────────────────────────────── menus */

/* Menu under construction, as the flat array FLTK walks: a submenu title is
   followed by its entries and an entry without a label. Fl_Menu_::add() is not
   used because it reads '/' in a label as a path and merges equal labels. */
static Fl_Menu_Item* g_menu_build = nullptr;
static int g_menu_build_count = 0;
static int g_menu_build_cap = 0;

static void menu_push(const char* label, Fl_Callback* cb, int id, int flags) {
    if (g_menu_build_count == g_menu_build_cap) {
        const int cap = g_menu_build_cap ? g_menu_build_cap * 2 : 32;
        Fl_Menu_Item* grown = (Fl_Menu_Item*)realloc(g_menu_build, (size_t)cap * sizeof(Fl_Menu_Item));
        if (!grown) return;
        g_menu_build = grown;
        g_menu_build_cap = cap;
    }
    Fl_Menu_Item item = {label ? strdup(label) : nullptr, 0, cb, (void*)(intptr_t)id, flags, kPlainLabel, 0, 0, 0};
    g_menu_build[g_menu_build_count++] = item;
}

/* Ends the menu under construction and hands it to the caller, who releases it
   with free_menu. Null when out of memory. */
static Fl_Menu_Item* take_menu(void) {
    menu_push(nullptr, nullptr, 0, 0);
    Fl_Menu_Item* items = g_menu_build;
    if (items) items[g_menu_build_count - 1].text = nullptr;
    g_menu_build = nullptr;
    g_menu_build_count = g_menu_build_cap = 0;
    return items;
}

static void free_menu(Fl_Menu_Item* items) {
    if (!items) return;
    for (int i = items->size(); i--;) free((void*)items[i].text);
    free(items);
}

static void menu_bar_cb(Fl_Widget*, void* data) {
    /* FLTK flips a checked entry when it is picked; in Win32 only the guest
       changes the mark, with CheckMenuItem. */
    const int i = g_menubar->value();
    if (g_menubar->mode(i) & FL_MENU_TOGGLE) g_menubar->mode(i, g_menubar->mode(i) ^ FL_MENU_VALUE);
    emit(FLTK_EVT_MENU_CMD, (int)(intptr_t)data, 0);
}

static int menu_flags(int flags) {
    return ((flags & FLTK_MENU_DISABLED) ? FL_MENU_INACTIVE : 0) |
           ((flags & FLTK_MENU_CHECKED) ? FL_MENU_TOGGLE | FL_MENU_VALUE : 0) |
           ((flags & FLTK_MENU_DIVIDER) ? FL_MENU_DIVIDER : 0);
}

void fltk_menu_item(const char* label, int id, int flags) {
    menu_push(label, menu_bar_cb, id, menu_flags(flags));
}

void fltk_menu_submenu(const char* label, int flags) {
    menu_push(label, nullptr, 0, menu_flags(flags) | FL_SUBMENU);
}

void fltk_menu_end_submenu(void) {
    menu_push(nullptr, nullptr, 0, 0);
}

void fltk_menu_show_bar(void) {
    static Fl_Menu_Item* shown = nullptr;
    Fl_Menu_Item* items = take_menu();
    if (!g_menubar || !items) return free_menu(items);
    g_menubar->menu(items);
    g_menubar->redraw();
    free_menu(shown);
    shown = items;
}

int fltk_menu_popup(int x, int y) {
    Fl_Menu_Item* items = take_menu();
    int id = 0;
    /* The bar lends its font and its window, which x and y are relative to. */
    if (g_menubar && items && items->text) {
        const Fl_Menu_Item* picked = items->popup(x, y + MENUBAR_H, nullptr, nullptr, g_menubar);
        if (picked) id = (int)picked->argument();
    }
    free_menu(items);
    return id;
}

/* Index of the menu entry carrying `id` as its user data, or -1. Ids above
 * 0x10000 are the bar's submenus by number, which carry none. */
static int find_menu_item(int id) {
    int submenus = 0x10000;
    for (int i = 0; g_menubar && i < g_menubar->size(); i++) {
        const Fl_Menu_Item* item = &g_menubar->menu()[i];
        if (!item->label()) continue;
        if ((item->submenu() ? ++submenus : item->argument()) == id) return i;
    }
    return -1;
}

void fltk_enable_menu_item(int id, int enabled) {
    const int i = find_menu_item(id);
    if (i < 0) return;
    const int mode = g_menubar->mode(i);
    g_menubar->mode(i, enabled ? mode & ~FL_MENU_INACTIVE : mode | FL_MENU_INACTIVE);
    g_menubar->redraw();
}

void fltk_check_menu_item(int id, int checked) {
    const int i = find_menu_item(id);
    if (i < 0 || g_menubar->menu()[i].submenu()) return;
    const int mode = g_menubar->mode(i) | FL_MENU_TOGGLE;
    g_menubar->mode(i, checked ? mode | FL_MENU_VALUE : mode & ~FL_MENU_VALUE);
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
                Fl_Box* line = new Fl_Box(0, 0, inner_w, line_h);
                line->copy_label(seg);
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

#include <FL/Fl_Check_Button.H>
#include <FL/Fl_Light_Button.H>
#include <FL/Fl_Round_Button.H>
#include <FL/Fl_Hold_Browser.H>
#include <FL/Fl_Choice.H>
#include <FL/Fl_Tabs.H>
#include <FL/Fl_Group.H>
#include <FL/Fl_Color_Chooser.H>
#include <FL/Fl_Progress.H>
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
    w->textfont(FL_HELVETICA);
    w->textsize(kEraTextSize);
    w->textcolor(FL_BLACK);
    w->box(FL_DOWN_BOX);
    w->color(FL_WHITE);
    w->selection_color(sys_sel());
}
static void era_choice(Fl_Choice* w) {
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

/* The newest first: an open dialog's controls come before the window's. */
static CtrlEntry* find_ctrl_entry(int id) {
    for (int i = g_ctrl_count; i--;) {
        if (g_ctrls[i].id == id) return &g_ctrls[i];
    }
    return nullptr;
}

static Fl_Widget* find_ctrl(int id) {
    const CtrlEntry* e = find_ctrl_entry(id);
    return e ? e->widget : nullptr;
}

static void register_ctrl(int id, Fl_Widget* w, const char* cls) {
    if (g_ctrl_count == g_ctrl_cap) {
        const int cap = g_ctrl_cap ? g_ctrl_cap * 2 : 64;
        CtrlEntry* grown = (CtrlEntry*)realloc(g_ctrls, (size_t)cap * sizeof(CtrlEntry));
        if (!grown) return;
        g_ctrls = grown;
        g_ctrl_cap = cap;
    }
    CtrlEntry* e = &g_ctrls[g_ctrl_count++];
    e->id = id;
    e->widget = w;
    snprintf(e->cls, sizeof(e->cls), "%s", cls);
}

/* Deletes the registered controls of `parent`. */
static void delete_ctrls(const Fl_Group* parent) {
    int kept = 0;
    for (int i = 0; i < g_ctrl_count; i++) {
        if (g_ctrls[i].widget->parent() == parent) delete g_ctrls[i].widget;
        else g_ctrls[kept++] = g_ctrls[i];
    }
    g_ctrl_count = kept;
}

static int ctrl_id_of(Fl_Widget* wgt) {
    for (int i = 0; i < g_ctrl_count; i++) {
        if (g_ctrls[i].widget == wgt) return g_ctrls[i].id;
    }
    return 0;
}

/* Every guest control reports its activation, by pointer or keyboard, as a
   command: without it the highlight or value changes in silence and the guest
   is never told (WCAG 2.1.1, 4.1.2). */
static void ctrl_cb(Fl_Widget* w, void*) {
    emit(FLTK_EVT_MENU_CMD, ctrl_id_of(w), 0);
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

/* Only the captions of buttons and statics have mnemonics: there '&' marks the
   next letter. Everywhere else it is part of the text. FLTK itself reads the
   marker in a button's label (`is_button`), as Win32 does, but not in a box's. */
static void ctrl_text(char* out, const char* cls, bool is_button, const char* text, size_t cap) {
    if (!is_button && (strstr(cls, "Button") || strstr(cls, "Static"))) strip_accel(out, text ? text : "", cap);
    else snprintf(out, cap, "%s", text ? text : "");
}

/* The Static drawn left of (x, y) in `parent`, the FLTK twin of siblingCaption
   in app.js: it names the field beside it for a screen reader, which would
   otherwise announce a bare "edit" (WCAG 4.1.2). */
static const char* caption_beside(const Fl_Group* parent, int x, int y) {
    const Fl_Widget* best = nullptr;
    for (int i = 0; i < g_ctrl_count; i++) {
        const Fl_Widget* w = g_ctrls[i].widget;
        if (w->parent() == parent && strstr(g_ctrls[i].cls, "Static") && w->label() &&
            w->x() < x && abs(w->y() - y) < 18 && (!best || w->x() > best->x())) best = w;
    }
    return best ? best->label() : nullptr;
}

/* Creates the control in `parent`, at window coordinates, and registers it. */
static Fl_Widget* make_control(Fl_Group* parent, const char* cls, int id, int x, int cy, int w, int h,
                               unsigned style, const char* text) {
    char label[512];
    ctrl_text(label, cls, strstr(cls, "Button") && (style & 0xF) != 7, text, sizeof(label));
    const char* caption = caption_beside(parent, x, cy);
    Fl_Widget* wid;
    Fl_Group::current(nullptr);

    if (strstr(cls, "Button")) {
        const unsigned bs_type = style & 0xF;
        const bool is_check = bs_type == 2 || bs_type == 3;
        const bool is_radio = bs_type == 4 || bs_type == 9;
        Fl_Widget* b;
        if (bs_type == 7) {
            /* BS_GROUPBOX: a frame around the controls it groups */
            b = new Fl_Box(FL_ENGRAVED_FRAME, x, cy, w, h, label[0] ? label : nullptr);
            b->align(FL_ALIGN_TOP | FL_ALIGN_LEFT | FL_ALIGN_INSIDE);
        } else if (is_check) {
            /* BS_CHECKBOX / BS_AUTOCHECKBOX */
            b = new Fl_Check_Button(x, cy, w, h, label[0] ? label : nullptr);
        } else if (is_radio) {
            /* BS_RADIOBUTTON / BS_AUTORADIOBUTTON */
            b = new Fl_Round_Button(x, cy, w, h, label[0] ? label : nullptr);
        } else {
            b = new Fl_Button(x, cy, w, h, label[0] ? label : nullptr);
        }
        era_text(b);
        /* Raised face like .win2k-button; check/radio keep FLTK's own
           glyph boxes but take the era label face above. */
        if (!is_check && !is_radio && bs_type != 7) era_button(b);
        b->callback(ctrl_cb);
        wid = b;
    } else if (strstr(cls, "SysTabControl32")) {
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
        tabs->end();
        tabs->callback(ctrl_cb);
        wid = tabs;
    } else if (strstr(cls, "Edit")) {
        Fl_Input* in = (style & 4) ? new Fl_Multiline_Input(x, cy, w, h) : new Fl_Input(x, cy, w, h); /* ES_MULTILINE */
        if (style & 0x20) in->type(FL_SECRET_INPUT); /* ES_PASSWORD */
        era_input(in);
        in->value(label);
        in->tooltip(caption ? caption : "Text input");
        wid = in;
    } else if (strstr(cls, "ListBox") || strstr(cls, "SysListView32") || strstr(cls, "SysTreeView32")) {
        Fl_Hold_Browser* lb = new Fl_Hold_Browser(x, cy, w, h);
        era_browser(lb);
        lb->format_char(0); /* an '@' in an item is text */
        lb->tooltip(caption ? caption : label[0] ? label : (strstr(cls, "SysTreeView32") ? "Tree" : "List"));
        lb->callback(ctrl_cb);
        wid = lb;
    } else if (strstr(cls, "ComboBox")) {
        /* The height of a combo with a drop-down includes the open list. */
        const bool drops = (style & 3) != 1; /* CBS_SIMPLE */
        Fl_Choice* c = new Fl_Choice(x, cy, w, drops && h > 22 ? 22 : h);
        era_choice(c);
        c->tooltip(caption ? caption : "List");
        c->callback(ctrl_cb);
        wid = c;
    } else if (strstr(cls, "msctls_progress32")) {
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
    } else if (strstr(cls, "msctls_statusbar32")) {
        /* Status bar: sunken box pinned to the bottom of the client area */
        Fl_Box* sb = new Fl_Box(0, 0, 0, 0);
        era_text(sb);
        sb->box(FL_DOWN_BOX);
        sb->color(FL_BACKGROUND_COLOR);
        sb->labelcolor(FL_FOREGROUND_COLOR);
        sb->align(FL_ALIGN_LEFT | FL_ALIGN_INSIDE | FL_ALIGN_CLIP);
        if (label[0]) sb->copy_label(label);
        wid = sb;
    } else if (strstr(cls, "msctls_trackbar32")) {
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
        sl->callback(ctrl_cb);
        wid = sl;
    } else if (strstr(cls, "msctls_updown32")) {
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
        sp->callback(ctrl_cb);
        wid = sp;
    } else if (strstr(cls, "SysDateTimePick32")) {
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

    /* FLTK keeps the pointers it was given, and `label` ends with this call. */
    wid->copy_label(wid->label());
    wid->copy_tooltip(wid->tooltip());
    parent->add(wid);
    register_ctrl(id, wid, cls);
    if (strstr(cls, "msctls_statusbar32")) layout_statusbar();
    return wid;
}

void fltk_add_control(const char* cls, int id, int x, int y, int w, int h,
                      unsigned style, const char* text) {
    if (!g_window) return;
    /* A control made again under its id replaces the first, as on the web. */
    for (int i = 0; i < g_ctrl_count; i++) {
        if (g_ctrls[i].id != id || g_ctrls[i].widget->parent() != g_window) continue;
        delete g_ctrls[i].widget;
        memmove(&g_ctrls[i], &g_ctrls[i + 1], (size_t)(--g_ctrl_count - i) * sizeof(CtrlEntry));
        break;
    }
    make_control(g_window, cls, id, x, y + MENUBAR_H, w, h, style, text)->redraw();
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
        if (strstr(g_ctrls[i].cls, "msctls_statusbar32")) return g_ctrls[i].widget;
    }
    return nullptr;
}

static Fl_Box** g_sb_panes = nullptr;
static int g_sb_pane_count = 0;
static int g_sb_pane_cap = 0;

/* Puts the bar on the bottom edge of the window, and the panes in it. */
static void layout_statusbar(void) {
    Fl_Widget* container = find_statusbar_container();
    if (!container) return;
    container->resize(0, g_window->h() - 20, g_window->w(), 20);
    if (g_sb_pane_count <= 0) return;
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
    Fl_Group::current(nullptr);
    for (int i = 0; i < count; i++) {
        Fl_Box* pane = new Fl_Box(0, container->y(), 0, container->h(), "");
        era_text(pane);
        pane->box(FL_FLAT_BOX);
        pane->color(container->color());
        pane->labelcolor(container->labelcolor());
        pane->align(FL_ALIGN_LEFT | FL_ALIGN_INSIDE | FL_ALIGN_CLIP);
        container->parent()->add(pane);
        g_sb_panes[i] = pane;
        g_sb_pane_count += 1;
    }
    layout_statusbar();
    g_window->redraw();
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
    ctrl_text(label, e->cls, dynamic_cast<Fl_Button*>(w) != nullptr, text, sizeof(label));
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
        if (label[0]) w->copy_tooltip(label);
        return;
    }
    if (Fl_Input* in = dynamic_cast<Fl_Input*>(w)) {
        in->value(label);
        return;
    }
    if (e->cls[0] && strstr(e->cls, "SysDateTimePick32")) return;
    if (Fl_Choice* ch = dynamic_cast<Fl_Choice*>(w)) {
        /* A combo's text is the chosen entry. */
        for (int i = 0; ch->menu() && ch->menu()[i].label(); i++) {
            if (strcmp(ch->menu()[i].label(), label) == 0) { ch->value(i); return; }
        }
        return;
    }
    /* Button/Static/status bar: the text is the visible caption. An empty
       update keeps the caption the guest drew at creation: copy_label(null)
       blanked the button, and a button with no name is invisible to AT
       (WCAG 4.1.2). The web path's setGuestText keeps it the same way. */
    if (label[0]) w->copy_label(label);
}

/* The tooltip is the bar's name, so it carries the percentage a screen reader
   speaks (WCAG 4.1.2). The previous ", N percent" goes first, or the name grows
   on every update. */
static void name_progress(Fl_Progress* p) {
    char base[64];
    const char* cur = p->tooltip() ? p->tooltip() : "Progress";
    snprintf(base, sizeof(base), "%.*s", (int)strcspn(cur, ","), cur);
    const float span = p->maximum() - p->minimum();
    char tip[96];
    snprintf(tip, sizeof(tip), "%s, %d percent", base, span > 0 ? (int)((p->value() - p->minimum()) * 100 / span) : 0);
    p->copy_tooltip(tip);
}

void fltk_update_control_value(int id, int value) {
    Fl_Widget* w = find_ctrl(id);
    if (Fl_Progress* p = dynamic_cast<Fl_Progress*>(w)) {
        p->value((float)value);
        name_progress(p);
    }
    if (Fl_Slider* sl = dynamic_cast<Fl_Slider*>(w)) sl->value(value);
    if (Fl_Spinner* sp = dynamic_cast<Fl_Spinner*>(w)) sp->value(value);
}

/* Focus held before a modal/host dialog opened, restored when it hides.
 * Without it focus is left on the hidden dialog: a keyboard user tabs into
 * nothing and a screen reader has no anchor in the main window (WCAG 2.4.3).
 * Mirrors hideDialog's dialogReturnFocus on the web path. */
static Fl_Widget* saved_dialog_focus = nullptr;
static void save_dialog_focus(void) {
    /* The guest may delete the control while the dialog is open. */
    if (!saved_dialog_focus) Fl::watch_widget_pointer(saved_dialog_focus);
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
static bool run_button(Fl_Button* b) {
    if (!b || !b->visible() || !b->active()) return false;
    b->do_callback();
    return true;
}
/* Enter: runs `def` unless a multiline field has the focus. */
static bool enter_runs_default(Fl_Button* def) {
    const Fl_Input* in = dynamic_cast<const Fl_Input*>(Fl::focus());
    if (in && in->type() == FL_MULTILINE_INPUT) return false;
    return run_button(def);
}
static bool host_dialog_key(int ev) {
    if (ev != FL_KEYDOWN) return false;
    if (Fl::event_key() == FL_Enter) return enter_runs_default(g_host_default);
    return Fl::event_key() == FL_Escape && run_button(g_host_cancel);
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
    if (ev == FL_CLOSE && run_button(g_host_cancel)) return 1;
    return Fl_Window::handle(ev);
}

/* A fresh host dialog in place of `slot`, with no default or cancel yet. */
static Fl_Window* new_host_dialog(Fl_Window*& slot, int w, int h, const char* title) {
    delete slot;
    g_host_default = nullptr;
    g_host_cancel = nullptr;
    slot = new ZineHostWindow(w, h, title);
    slot->color(sys_face());
    add_host_accent(slot);
    return slot;
}

static Fl_Button* add_button(int x, int y, int w, const char* label, Fl_Callback* cb, void* data = nullptr) {
    Fl_Button* b = new Fl_Button(x, y, w, 26, label);
    era_button(b);
    b->callback(cb, data);
    return b;
}

/* The confirm/cancel pair. Enter confirms, Escape and the close box cancel
   (host_dialog_key), as the web twin's default button and dismissDialog do. */
static void add_confirm_cancel(int x, int y, int w, const char* confirm, Fl_Callback* on_confirm,
                               Fl_Callback* on_cancel, void* data = nullptr) {
    g_host_default = add_button(x, y, w, confirm, on_confirm, data);
    g_host_cancel = add_button(x + w + 10, y, w, "Cancel", on_cancel);
}

static void add_caption(int x, int y, int w, int h, const char* text, Fl_Align align) {
    Fl_Box* b = new Fl_Box(FL_NO_BOX, x, y, w, h, nullptr);
    b->copy_label(text);
    era_text(b);
    b->align(align | FL_ALIGN_INSIDE);
}

/* `name` becomes the tooltip, FLTK's only AT name: the neighboring captions
   are decoration, not associations, and an unnamed field is announced by its
   value alone (WCAG 4.1.2). */
static Fl_Input* add_field(int x, int y, int w, const char* name, const char* value) {
    Fl_Input* in = new Fl_Input(x, y, w, 25);
    era_input(in);
    in->tooltip(name);
    in->value(value);
    return in;
}

static Fl_Input* add_int_field(int x, int y, int w, const char* name, int value) {
    char buf[16];
    snprintf(buf, sizeof(buf), "%d", value);
    return add_field(x, y, w, name, buf);
}

/* Inline error slot, empty until a bad field needs its fix named in place, as
   the web twins do. */
static Fl_Box* add_error_slot(int x, int y, int w, int h) {
    Fl_Box* b = new Fl_Box(FL_NO_BOX, x, y, w, h, "");
    b->align(FL_ALIGN_INSIDE | FL_ALIGN_LEFT | FL_ALIGN_TOP);
    b->labelcolor(sys_error());
    b->labelsize(11);
    return b;
}

/* Shows the dialog modally and lands focus on `first`: a modal that never
   takes focus leaves a keyboard user tabbing through the window behind it
   (WCAG 2.4.3). */
static void show_host_dialog(Fl_Window* win, Fl_Widget* first) {
    win->end();
    win->set_modal();
    win->show();
    first->take_focus();
    Fl::check();
}

static void close_host_dialog(Fl_Widget* button) {
    if (button->window()) button->window()->hide();
    restore_dialog_focus();
}

void fltk_open_color_dialog(unsigned initial) {
    static Fl_Window* cw = nullptr;
    save_dialog_focus();
    new_host_dialog(cw, 320, 220, "Choose Color");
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
    add_confirm_cancel(150, 180, 70, "OK", [](Fl_Widget* w, void* d) {
        Fl_Color_Chooser* ch = (Fl_Color_Chooser*)d;
        /* r()/g()/b() return 0..1 doubles; round back to 0..255 the same
           way fl_color_chooser() does for uchar outputs. */
        unsigned char r = (unsigned char)(ch->r() * 255.0 + 0.5);
        unsigned char g = (unsigned char)(ch->g() * 255.0 + 0.5);
        unsigned char b = (unsigned char)(ch->b() * 255.0 + 0.5);
        emit(FLTK_EVT_COLOR_SEL, (r << 16) | (g << 8) | b, 0);
        close_host_dialog(w);
    }, [](Fl_Widget* w, void*) {
        emit(FLTK_EVT_COLOR_SEL, -1, 0);
        close_host_dialog(w);
    }, cc);
    show_host_dialog(cw, cc);
}

void fltk_set_control_color(int id, unsigned color) {
    Fl_Widget* wid = find_ctrl(id);
    if (!wid) return;
    wid->color(fl_rgb_color((color >> 16) & 0xFF, (color >> 8) & 0xFF, color & 0xFF));
    wid->redraw();
}

void fltk_set_listbox_items(int id, const char* items, int count) {
    Fl_Widget* wid = find_ctrl(id);
    if (!wid) return;
    Fl_Hold_Browser* lb = dynamic_cast<Fl_Hold_Browser*>(wid);
    Fl_Choice* ch = dynamic_cast<Fl_Choice*>(wid);
    Fl_Tabs* tabs = dynamic_cast<Fl_Tabs*>(wid);
    if (!lb && !ch && !tabs) return;
    if (lb) lb->clear();
    if (tabs) tabs->clear();
    const char* const end = items + count;
    const char* start = items;
    for (const char* p = items;; p++) {
        if (p == end || *p == '\n') {
            int len = (int)(p - start);
            if (len > 0) {
                char* tmp = (char*)malloc(len + 1);
                memcpy(tmp, start, len);
                tmp[len] = 0;
                if (lb) lb->add(tmp);
                if (ch) menu_push(tmp, nullptr, 0, 0);
                if (tabs) {
                    Fl_Group* g = new Fl_Group(tabs->x(), tabs->y() + 22, tabs->w(), tabs->h() - 22); /* below the tab row */
                    g->copy_label(tmp);
                    era_text(g);
                    g->color(sys_face());
                    g->selection_color(sys_face());
                    tabs->add(g);
                    g->end();
                }
                free(tmp);
            }
            if (p == end) break;
            start = p + 1;
        }
    }
    if (ch) {
        /* The widget keeps the array it is given; its user data owns it. */
        Fl_Menu_Item* old = (Fl_Menu_Item*)ch->user_data();
        Fl_Menu_Item* entries = take_menu();
        ch->menu(entries);
        ch->user_data(entries);
        free_menu(old);
    }
    wid->redraw();
}

void fltk_set_control_checked(int id, int checked) {
    Fl_Widget* wid = find_ctrl(id);
    if (!wid) return;
    /* The base of both the check and the radio button. */
    if (Fl_Light_Button* lb = dynamic_cast<Fl_Light_Button*>(wid)) {
        lb->value(checked ? 1 : 0);
        lb->redraw();
    }
}

void fltk_update_control_range(int id, int min, int max) {
    Fl_Widget* w = find_ctrl(id);
    if (Fl_Progress* p = dynamic_cast<Fl_Progress*>(w)) {
        /* A guest PBM_SETRANGE with max <= min has no span to fill; handing
           FLTK an inverted/degenerate range makes its draw divide by the
           (non-positive) span. Collapse to the empty interval at min, the
           same value the web backend reports for a degenerate range. */
        p->minimum((float)min);
        p->maximum((float)(max > min ? max : min));
        name_progress(p);
    }
    /* The value moves inside the new range, as Win32 moves the position. */
    if (Fl_Slider* sl = dynamic_cast<Fl_Slider*>(w)) {
        sl->bounds(min, max);
        sl->value(sl->clamp(sl->value()));
    }
    if (Fl_Spinner* sp = dynamic_cast<Fl_Spinner*>(w)) {
        /* An up-down control may count downwards (min > max). */
        const int lo = min < max ? min : max, hi = min < max ? max : min;
        sp->range(lo, hi);
        sp->value(sp->value() < lo ? lo : sp->value() > hi ? hi : sp->value());
    }
}

/* ─────────────────────────────────── modal dialogs */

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

/* Guest-dialog keys the web dialog already answers (app.js onkeydown +
   dismissDialog): Enter runs the BS_DEFPUSHBUTTON, Escape reports
   IDCANCEL (2). Without them a keyboard user in this dialog can neither
   confirm from a text field nor dismiss: the close box only hides the
   window, so the guest waits forever (WCAG 2.1.1). Enter in a multiline
   field still inserts the newline; Esc only reports, never hides. */
static Fl_Button* g_dialog_default = nullptr;
static bool dialog_handle_key(int ev) {
    if (ev != FL_KEYDOWN) return false;
    if (Fl::event_key() == FL_Enter) return enter_runs_default(g_dialog_default);
    if (Fl::event_key() != FL_Escape) return false;
    emit(FLTK_EVT_MENU_CMD, 2, 0);
    return true;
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
        emit(FLTK_EVT_MENU_CMD, 2, 0);
        return 1;
    }
    return Fl_Window::handle(ev);
}

ZineDialogWindow::~ZineDialogWindow() = default;

static void delete_dialog(void) {
    if (!g_dialog) return;
    delete_ctrls(g_dialog);
    delete g_dialog;
    g_dialog = nullptr;
}

void fltk_show_dialog(const char* title, int cx, int cy) {
    save_dialog_focus();
    delete_dialog();
    g_dialog_default = nullptr;
    g_dialog = new ZineDialogWindow(dlgToPx((float)cx, DLG_SCALE_X), dlgToPx((float)cy, DLG_SCALE_Y), nullptr);
    g_dialog->copy_label(title);
    g_dialog->end();
}

static Fl_Widget* make_dialog_control(Fl_Group* parent, int top, const char* cls, int id, int x, int y,
                                      int cx, int cy, unsigned style, const char* text) {
    const int w = dlgToPx((float)cx, DLG_SCALE_X), h = dlgToPx((float)cy, DLG_SCALE_Y);
    return make_control(parent, cls, id, dlgToPx((float)x, DLG_SCALE_X), top + dlgToPx((float)y, DLG_SCALE_Y),
                        w < 1 ? 1 : w, h < 1 ? 1 : h, style, text);
}

void fltk_add_dialog_item(const char* cls, int id, int x, int y, int cx, int cy,
                          const char* text, unsigned style) {
    if (!g_dialog) return;
    Fl_Widget* w = make_dialog_control(g_dialog, 0, cls, id, x, y, cx, cy, style, text);
    /* BS_DEFPUSHBUTTON (style & 0xF == 1): the Enter key runs it and
       initial focus lands on it, as the web dialog does (WCAG 2.1.1,
       2.4.3). First default wins; the guest marks one. */
    if (strstr(cls, "Button") && (style & 0xF) == 1 && !g_dialog_default) g_dialog_default = (Fl_Button*)w;
}

void fltk_begin_controls(const char* title, int cx, int cy) {
    if (!g_window) return;
    fltk_statusbar_set_parts(0);
    delete_ctrls(g_window);
    if (title && title[0]) fltk_set_title(title);
    fltk_resize_window(g_window->x(), g_window->y(), dlgToPx((float)cx, DLG_SCALE_X), dlgToPx((float)cy, DLG_SCALE_Y));
}

void fltk_add_dialog_control(const char* cls, int id, int x, int y, int cx, int cy,
                             const char* text, unsigned style) {
    if (g_window) make_dialog_control(g_window, MENUBAR_H, cls, id, x, y, cx, cy, style, text)->redraw();
}

void fltk_finish_dialog(void) {
    if (!g_dialog) return;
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
    delete_dialog();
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

void fltk_open_file_dialog(const char* filters, int is_save) {
    Fl_Native_File_Chooser nc(is_save ? Fl_Native_File_Chooser::BROWSE_SAVE_FILE
                                      : Fl_Native_File_Chooser::BROWSE_FILE);
    nc.title(is_save ? "Save As" : "Open");
    if (filters && filters[0]) nc.filter(filters);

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

/* Defined below beside the print dialog; the font dialog validates its
   size field the same way (see font_ok_cb). */
static bool parse_int_field(Fl_Input* in, int lo, int hi, int* out);
static void show_field_error(Fl_Box* err, const char* msg, Fl_Input* bad);

static void update_font_preview() {
    int idx = g_font_choice->value();
    g_font_preview->labelfont((Fl_Font)(idx >= 0 ? idx : 0));
    int sz = 10;
    if (parse_int_field(g_font_size, 1, 72, &sz)) {
        g_font_preview->labelsize(sz);
        g_font_error->label("");
    }
    g_font_preview->redraw();
}

static void font_change_cb(Fl_Widget*, void*) {
    update_font_preview();
}

static void font_ok_cb(Fl_Widget* w, void*) {
    /* Keep the dialog open and name the fix in place, as the web twin does
       inline: closing over a silently-defaulted size told the user a size
       they never chose. */
    int sz = 0;
    if (!parse_int_field(g_font_size, 1, 72, &sz)) {
        show_field_error(g_font_error, "Enter a size from 1 to 72.", g_font_size);
        return;
    }
    int idx = g_font_choice->value();
    const char* nm = idx >= 0 ? (*g_font_names)[idx].c_str() : "MS Sans Serif";
    g_font_error->label("");
    if (g_font_cb) g_font_cb(nm, sz, g_font_bold->value(), g_font_italic->value(), 0);
    close_host_dialog(w);
}

static void font_cancel_cb(Fl_Widget* w, void*) {
    if (g_font_cb) g_font_cb("", 0, 0, 0, 1);
    close_host_dialog(w);
}

void fltk_open_font_dialog(const char* face, int size, int bold, int italic) {
    static Fl_Window* fw = nullptr;
    save_dialog_focus();
    if (!g_font_names) g_font_names = new std::vector<std::string>();
    g_font_names->clear();

    int nfonts = Fl::set_fonts();
    for (int i = 0; i < nfonts; i++) {
        const char* nm = Fl::get_font_name((Fl_Font)i);
        if (nm && nm[0]) g_font_names->push_back(nm);
    }

    new_host_dialog(fw, 430, 300, "Choose Font");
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

    g_font_size = add_int_field(330, 25, 60, "Size", size >= 1 ? size : 10);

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

    g_font_error = add_error_slot(50, 195, 340, 18);
    add_confirm_cancel(240, 260, 70, "OK", font_ok_cb, font_cancel_cb);
    g_font_choice->callback(font_change_cb);
    g_font_size->callback(font_change_cb);
    g_font_bold->callback(font_change_cb);
    g_font_italic->callback(font_change_cb);

    update_font_preview();

    show_host_dialog(fw, g_font_choice);
}

/* ─────────────────────────────── edit / rich-edit control */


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
    if (!g_window) return;
    /* Over the whole canvas until the guest sizes it, as on the web. */
    const int w = g_window->w(), h = g_window->h() - MENUBAR_H;
    g_edit_input = multiline ? new Fl_Multiline_Input(0, MENUBAR_H, w, h) : new Fl_Input(0, MENUBAR_H, w, h);
    g_window->add(g_edit_input);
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
    g_edit_input->take_focus();
    g_window->redraw();
}

void fltk_edit_resize(int x, int y, int w, int h) {
    if (g_edit_input) { g_edit_input->resize(x, y + MENUBAR_H, w, h); g_window->redraw(); }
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
    const char* s = in->value();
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
/* Inline-error helper: name the fix in place, matching the web print
   dialog, instead of a bare refocus that reads as a dead Print button. */
static void show_field_error(Fl_Box* err, const char* msg, Fl_Input* bad) {
    err->label(msg);
    err->redraw();
    bad->take_focus();
    bad->insert_position(0);
}
static void print_ok_cb(Fl_Widget* w, void*) {
    int from, to, copies;
    if (!parse_int_field(g_print_from, 1, 99999, &from)) { show_field_error(g_print_error, "Enter a number for From.", g_print_from); return; }
    if (!parse_int_field(g_print_to, 1, 99999, &to)) { show_field_error(g_print_error, "Enter a number for To.", g_print_to); return; }
    if (to < from) { show_field_error(g_print_error, "The \"To\" page cannot be before the \"From\" page.", g_print_to); return; }
    if (!parse_int_field(g_print_copies, 1, 999, &copies)) { show_field_error(g_print_error, "Enter a number for Copies.", g_print_copies); return; }
    if (g_print_cb) g_print_cb(from, to, copies, 0);
    close_host_dialog(w);
}

static void print_cancel_cb(Fl_Widget* w, void*) {
    if (g_print_cb) g_print_cb(0, 0, 0, 1);
    close_host_dialog(w);
}

void fltk_open_print_dialog(int from_page, int to_page, int min_page, int max_page, int copies) {
    static Fl_Window* pw = nullptr;
    save_dialog_focus();
    if (copies < 1) copies = 1;
    if (from_page < min_page) from_page = min_page;
    if (to_page < from_page) to_page = from_page;
    if (to_page > max_page) to_page = max_page;

    new_host_dialog(pw, 300, 168, "Print");
    add_caption(10, 12, 60, 25, "Pages:", FL_ALIGN_RIGHT);
    g_print_from = add_int_field(80, 12, 40, "From page", from_page);
    g_print_to = add_int_field(140, 12, 40, "To page", to_page);
    add_caption(122, 12, 16, 25, "-", FL_ALIGN_CENTER);
    add_caption(10, 50, 60, 25, "Copies:", FL_ALIGN_RIGHT);
    g_print_copies = add_int_field(80, 50, 40, "Copies", copies);
    g_print_error = add_error_slot(10, 82, 280, 16);
    add_confirm_cancel(110, 122, 80, "Print", print_ok_cb, print_cancel_cb);
    show_host_dialog(pw, g_print_from);
}

/* ─────────────────────────────── find / replace dialog (modeless) */

static fltk_find_cb g_find_cb = nullptr;

void fltk_set_find_callback(fltk_find_cb cb) {
    g_find_cb = cb;
}

static Fl_Input* g_find_input = nullptr;
static Fl_Input* g_repl_input = nullptr;
static Fl_Check_Button* g_find_match = nullptr;
static Fl_Round_Button* g_find_up = nullptr;
static Fl_Box* g_find_error = nullptr;

static void find_cb(Fl_Widget*, void* data) {
    const char* action = (const char*)data;
    /* Empty search: keep the dialog open and name it inline, instead of
       posting a no-op the user cannot distinguish from a failed search, as
       the web twin does. Close always passes. */
    if (strcmp(action, "close") != 0 && !g_find_input->value()[0]) {
        show_field_error(g_find_error, "Type text to find.", g_find_input);
        return;
    }
    g_find_error->label("");
    g_find_error->redraw();
    if (g_find_cb) {
        g_find_cb(action, g_find_input->value(), g_repl_input ? g_repl_input->value() : "",
                  g_find_match->value(), g_find_up->value() ? 0 : 1);
    }
}

static Fl_Window* g_find_window = nullptr;

void fltk_close_find_dialog(void) {
    if (g_find_window) g_find_window->hide();
    delete g_find_window;
    g_find_window = nullptr;
}

static void find_input_changed_cb(Fl_Widget*, void*) {
    g_find_error->label("");
    g_find_error->redraw();
}

void fltk_open_find_dialog(const char* find_text, const char* replace_text, int is_replace) {
    const int W = 360;
    const int H = is_replace ? 208 : 148;
    new_host_dialog(g_find_window, W, H, is_replace ? "Replace" : "Find");

    add_caption(10, 14, 60, 25, "Find:", FL_ALIGN_RIGHT);
    g_find_input = add_field(80, 14, 250, "Find what", find_text);
    g_find_input->callback(find_input_changed_cb);
    g_find_error = add_error_slot(80, 40, 250, 16);

    int y = 58;
    g_repl_input = nullptr;
    if (is_replace) {
        add_caption(10, y, 60, 25, "Replace:", FL_ALIGN_RIGHT);
        g_repl_input = add_field(80, y, 250, "Replace with", replace_text);
        y += 34;
    }

    g_find_match = new Fl_Check_Button(80, y, 120, 22, "Match case");
    era_text(g_find_match);
    Fl_Round_Button* down = new Fl_Round_Button(210, y, 60, 22, "Down");
    era_text(down);
    g_find_up = new Fl_Round_Button(270, y, 60, 22, "Up");
    era_text(g_find_up);
    down->value(1);
    down->type(FL_RADIO_BUTTON);
    g_find_up->type(FL_RADIO_BUTTON);

    int by = H - 40;
    if (is_replace) {
        add_button(10, by, 90, "Replace", find_cb, (void*)"replace");
        add_button(105, by, 100, "Replace All", find_cb, (void*)"replace_all");
    }
    // Enter finds next; Escape/close-box close (host_dialog_key), as the web twin's default Find Next button and dismissDialog do. Close is the cancel slot: it reports "close" to the guest.
    g_host_default = add_button(210, by, 80, "Find Next", find_cb, (void*)"find_next");
    g_host_cancel = add_button(295, by, 55, "Close", find_cb, (void*)"close");
    show_host_dialog(g_find_window, g_find_input);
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
        g_pagesetup_cb(left, top, right, bottom, 8500, 11000, g_ps_landscape->value(), 0);
    }
    close_host_dialog(w);
}

static void ps_cancel_cb(Fl_Widget* w, void*) {
    if (g_pagesetup_cb) g_pagesetup_cb(0, 0, 0, 0, 0, 0, 0, 1);
    close_host_dialog(w);
}

void fltk_open_page_setup_dialog(int left, int top, int right, int bottom, int paper_w, int paper_h, int orientation, const char* units) {
    (void)paper_w; (void)paper_h;
    static Fl_Window* pw = nullptr;
    save_dialog_focus();
    new_host_dialog(pw, 320, 228, "Page Setup");

    /* The web twin names the unit ("Margins (0.001 in):"); margins typed
       without it are guesses at the guest's scale. */
    char margin_title[64];
    if (units[0]) {
        snprintf(margin_title, sizeof(margin_title), "Margins (%s):", units);
    } else {
        snprintf(margin_title, sizeof(margin_title), "Margins:");
    }
    add_caption(10, 10, 300, 18, margin_title, FL_ALIGN_LEFT);
    add_caption(10, 34, 60, 25, "Left:", FL_ALIGN_RIGHT);
    g_ps_left = add_int_field(78, 34, 60, "Left margin", left);
    add_caption(150, 34, 60, 25, "Top:", FL_ALIGN_RIGHT);
    g_ps_top = add_int_field(218, 34, 60, "Top margin", top);
    add_caption(10, 66, 60, 25, "Right:", FL_ALIGN_RIGHT);
    g_ps_right = add_int_field(78, 66, 60, "Right margin", right);
    add_caption(150, 66, 60, 25, "Bottom:", FL_ALIGN_RIGHT);
    g_ps_bottom = add_int_field(218, 66, 60, "Bottom margin", bottom);

    g_ps_landscape = new Fl_Check_Button(10, 100, 120, 22, "Landscape");
    era_text(g_ps_landscape);
    g_ps_landscape->value(orientation ? 1 : 0);

    g_ps_error = add_error_slot(10, 128, 300, 16);
    add_confirm_cancel(110, 183, 80, "OK", ps_ok_cb, ps_cancel_cb);
    show_host_dialog(pw, g_ps_left);
}
