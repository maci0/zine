/*
 * C-callable FLTK 1.4 bridge for fltk_ui.zig. Covers windows, framebuffer
 * blits, the menu bar, dialogs, and threading.
 */

#include <FL/Fl.H>
#include <FL/Fl_Box.H>
#include <FL/Fl_Button.H>
#include <FL/Fl_Check_Button.H>
#include <FL/Fl_Choice.H>
#include <FL/Fl_Color_Chooser.H>
#include <FL/Fl_Double_Window.H>
#include <FL/Fl_Hold_Browser.H>
#include <FL/Fl_ICO_Image.H>
#include <FL/Fl_Input.H>
#include <FL/Fl_Menu_Bar.H>
#include <FL/Fl_Multiline_Input.H>
#include <FL/Fl_Native_File_Chooser.H>
#include <FL/Fl_Progress.H>
#include <FL/Fl_RGB_Image.H>
#include <FL/Fl_Round_Button.H>
#include <FL/Fl_Scroll.H>
#include <FL/Fl_Slider.H>
#include <FL/Fl_Spinner.H>
#include <FL/Fl_Tabs.H>
#include <FL/fl_draw.H>
#include <cstring>
#include <string>
#include <cstdlib>
#include <cstdio>
#include <cstdint>
#include <strings.h>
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

static fltk_callbacks    g_cb;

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
 * Tahoma. Guest controls take the same face, as they do in the web twin. */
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
/* The sunk white well with black text and navy selection, the twin of the web
 * theme's wells and ::selection. The navy is spelled per widget, so the well
 * does not depend on the global surviving a scheme change. */
template <class W> static void era_well(W* w, Fl_Boxtype box = FL_DOWN_BOX) {
    w->textfont(FL_HELVETICA);
    w->textsize(kEraTextSize);
    w->textcolor(FL_BLACK);
    w->box(box);
    w->color(FL_WHITE);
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

/* Adds one entry to a growable array; null when out of memory. */
template <class T> static T* grow(T*& items, int& count, int& cap) {
    if (count == cap) {
        T* grown = (T*)realloc(items, (size_t)(cap ? cap * 2 : 32) * sizeof(T));
        if (!grown) return nullptr;
        items = grown;
        cap = cap ? cap * 2 : 32;
    }
    return &items[count++];
}

/* ───────────────────────────────────────────── helpers */

/* Win32 virtual key of an FLTK key code (US layout), or 0. */
static int fltk_key_to_vk(int key) {
    if (key >= 'a' && key <= 'z') return key - 'a' + 'A';
    if (key >= '0' && key <= '9') return key;
    if (key > FL_F && key <= FL_F + 24) return 0x70 + key - FL_F - 1;
    if (key >= FL_KP + '0' && key <= FL_KP + '9') return 0x60 + key - FL_KP - '0';
    static const struct { int key, vk; } keys[] = {
        {FL_BackSpace, 0x08}, {FL_Tab, 0x09}, {FL_Enter, 0x0D}, {FL_KP_Enter, 0x0D},
        {FL_Shift_L, 0x10}, {FL_Shift_R, 0x10}, {FL_Control_L, 0x11}, {FL_Control_R, 0x11},
        {FL_Alt_L, 0x12}, {FL_Alt_R, 0x12}, {FL_Pause, 0x13}, {FL_Caps_Lock, 0x14},
        {FL_Escape, 0x1B}, {' ', 0x20}, {FL_Page_Up, 0x21}, {FL_Page_Down, 0x22},
        {FL_End, 0x23}, {FL_Home, 0x24}, {FL_Left, 0x25}, {FL_Up, 0x26},
        {FL_Right, 0x27}, {FL_Down, 0x28}, {FL_Insert, 0x2D}, {FL_Delete, 0x2E},
        {FL_Menu, 0x5D}, {FL_KP + '*', 0x6A}, {FL_KP + '+', 0x6B}, {FL_KP + '-', 0x6D},
        {FL_KP + '.', 0x6E}, {FL_KP + '/', 0x6F}, {FL_Num_Lock, 0x90}, {FL_Scroll_Lock, 0x91},
        {';', 0xBA}, {'=', 0xBB}, {',', 0xBC}, {'-', 0xBD}, {'.', 0xBE}, {'/', 0xBF},
        {'`', 0xC0}, {'[', 0xDB}, {'\\', 0xDC}, {']', 0xDD}, {'\'', 0xDE},
    };
    for (const auto& k : keys) if (k.key == key) return k.vk;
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
    g_cb.event(type, param1, param2);
}

/* Reports a pointer event in canvas coordinates, clamped below the menu bar. */
static void emit_mouse(int type) {
    int y = Fl::event_y() - MENUBAR_H;
    emit(type, Fl::event_x(), y < 0 ? 0 : y);
}

/* Reports a press or a release of a button Win32 has a message for; `left` is
   the event of the left button. */
static void emit_button(int left) {
    const int button = Fl::event_button();
    if (button >= FL_LEFT_MOUSE && button <= FL_RIGHT_MOUSE) emit_mouse(left + 2 * (button - FL_LEFT_MOUSE));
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
            /* The menu bar and the controls are children of this window and
               only see what it hands them. A press or a wheel turn they do not
               take is the guest's, as is every move. */
            case FL_PUSH:
                if (Fl_Double_Window::handle(event)) return 1;
                Fl::focus(this);
                emit_button(FLTK_EVT_LDOWN);
                return 1;
            case FL_RELEASE:
                emit_button(FLTK_EVT_LUP);
                return 1;
            case FL_MOVE:
                Fl_Double_Window::handle(event);
                emit_mouse(FLTK_EVT_MOVE);
                return 1;
            case FL_DRAG:
                emit_mouse(FLTK_EVT_MOVE);
                return 1;
            case FL_MOUSEWHEEL:
                /* Win32: a positive delta turns the wheel away from the user
                   (up), 120 per notch; FLTK's event_dy is negative there, and
                   0 for a horizontal wheel. */
                if (!Fl_Double_Window::handle(event) && Fl::event_dy()) emit(FLTK_EVT_WHEEL, -120 * Fl::event_dy(), 0);
                return 1;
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

void fltk_init(int w, int h, const char* title, const fltk_callbacks* callbacks) {
    g_cb = *callbacks;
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
       4.6:1, the same value as --sys-gray-text in win2k.css. */
    Fl::set_color(FL_INACTIVE_COLOR, fl_rgb_color(0x59, 0x59, 0x59));

    Fl::set_labeltype(kPlainLabel, draw_plain_label, measure_plain_label);

    Fl::scheme("none");  /* classic look, closest to Win2K */

    g_window = new ZineWindow(w, h + MENUBAR_H, title);
    g_window->color(FL_BACKGROUND_COLOR);
    /* FLTK runs the callback for the close box, and for an Escape no control
       took. The guest decides what closing does. */
    g_window->callback([](Fl_Widget*, void*) {
        if (Fl::callback_reason() != FL_REASON_CANCELLED) emit(FLTK_EVT_CLOSE, 0, 0);
    });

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

void fltk_resize_window(int w, int h) {
    if (g_window) g_window->size(w, h + MENUBAR_H);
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

/* ───────────────────────────────────────── menus */

/* Menu under construction, as the flat array FLTK walks: a submenu title is
   followed by its entries and an entry without a label. Fl_Menu_::add() is not
   used because it reads '/' in a label as a path and merges equal labels. */
static Fl_Menu_Item* g_menu_build = nullptr;
static int g_menu_build_count = 0;
static int g_menu_build_cap = 0;

static void menu_push(const char* label, Fl_Callback* cb, int id, int flags) {
    Fl_Menu_Item* item = grow(g_menu_build, g_menu_build_count, g_menu_build_cap);
    if (item) *item = {label ? strdup(label) : nullptr, 0, cb, (void*)(intptr_t)id, flags, kPlainLabel, 0, 0, 0};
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

void fltk_lock(void) {
    Fl::lock();
}

void fltk_unlock(void) {
    Fl::unlock();
}

}  /* extern "C" */

/* ───────────────────────────────────────── controls */

/* A choice that owns its entries, taken from the menu under construction. */
class ZineChoice : public Fl_Choice {
public:
    ZineChoice(int x, int y, int w, int h) : Fl_Choice(x, y, w, h) {}
    ~ZineChoice() override;
    void take_entries();
    /* Selects the entry that reads `text`. */
    void select(const char* text);

private:
    Fl_Menu_Item* entries = nullptr;
};
ZineChoice::~ZineChoice() {
    menu(nullptr);
    free_menu(entries);
}
void ZineChoice::take_entries() {
    Fl_Menu_Item* old = entries;
    entries = take_menu();
    menu(entries);
    free_menu(old);
}
void ZineChoice::select(const char* text) {
    for (int i = 0; i + 1 < size(); i++) {
        if (strcasecmp(entries[i].text, text) == 0) { value(i); return; }
    }
}
static void era_choice(Fl_Choice* w) {
    era_text(w);
    era_well(w, FL_THIN_DOWN_BOX);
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
    CtrlEntry* e = grow(g_ctrls, g_ctrl_count, g_ctrl_cap);
    if (!e) return;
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

/* Reports the text on each change by the user; value() from the guest calls nothing. */
static void edit_ctrl_cb(Fl_Widget* w, void*) {
    g_cb.control_text(ctrl_id_of(w), ((Fl_Input*)w)->value());
}

/* Only the captions of buttons and statics have mnemonics: there '&' marks the
   next letter. Everywhere else it is part of the text. FLTK itself reads the
   marker in a button's label (`is_button`), as Win32 does, but not in a box's. */
static std::string ctrl_text(const char* cls, bool is_button, const char* text) {
    if (is_button || !(strstr(cls, "Button") || strstr(cls, "Static"))) return text;
    std::string out;
    for (; *text; text++) {
        if (*text == '&' && !*++text) break;
        out += *text;
    }
    return out;
}

/* The Static drawn left of (x, y) in `parent`, the FLTK twin of siblingCaption
   in app.js: it names the field beside it for a screen reader, which would
   otherwise announce a bare "edit" (WCAG 4.1.2). */
static const char* caption_beside(const Fl_Group* parent, int x, int y) {
    const Fl_Widget* best = nullptr;
    for (int i = 0; i < g_ctrl_count; i++) {
        const Fl_Widget* w = g_ctrls[i].widget;
        if (w->parent() == parent && strstr(g_ctrls[i].cls, "Static") && w->label() && *w->label() &&
            w->x() < x && abs(w->y() - y) < 18 && (!best || w->x() > best->x())) best = w;
    }
    return best ? best->label() : nullptr;
}

/* Creates the control in `parent`, at window coordinates, and registers it. */
static Fl_Widget* make_control(Fl_Group* parent, const char* cls, int id, int x, int cy, int w, int h,
                               unsigned style, const char* text) {
    const std::string copy = ctrl_text(cls, strstr(cls, "Button") && (style & 0xF) != 7, text);
    const char* const label = copy.c_str();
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
            b = new Fl_Box(FL_ENGRAVED_FRAME, x, cy, w, h, label);
            b->align(FL_ALIGN_TOP | FL_ALIGN_LEFT | FL_ALIGN_INSIDE);
        } else if (is_check) {
            /* BS_CHECKBOX / BS_AUTOCHECKBOX */
            b = new Fl_Check_Button(x, cy, w, h, label);
        } else if (is_radio) {
            /* BS_RADIOBUTTON / BS_AUTORADIOBUTTON */
            b = new Fl_Round_Button(x, cy, w, h, label);
        } else {
            b = new Fl_Button(x, cy, w, h, label);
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
        tabs->callback(ctrl_cb);
        wid = tabs;
    } else if (strstr(cls, "Edit")) {
        Fl_Input* in = (style & 4) ? new Fl_Multiline_Input(x, cy, w, h) : new Fl_Input(x, cy, w, h); /* ES_MULTILINE */
        if (style & 0x20) in->type(FL_SECRET_INPUT); /* ES_PASSWORD */
        era_well(in);
        in->value(label);
        in->maximum_size(512); /* what the guest's edit control holds */
        in->readonly((style & 0x800) != 0); /* ES_READONLY */
        in->callback(edit_ctrl_cb);
        in->when(FL_WHEN_CHANGED);
        in->tooltip(caption ? caption : "Text input");
        wid = in;
    } else if (strstr(cls, "ListBox") || strstr(cls, "SysListView32") || strstr(cls, "SysTreeView32")) {
        Fl_Hold_Browser* lb = new Fl_Hold_Browser(x, cy, w, h);
        era_well(lb);
        lb->format_char(0); /* an '@' in an item is text */
        lb->tooltip(caption ? caption : label[0] ? label : (strstr(cls, "SysTreeView32") ? "Tree" : "List"));
        lb->callback(ctrl_cb);
        wid = lb;
    } else if (strstr(cls, "ComboBox")) {
        /* The height of a combo with a drop-down includes the open list. */
        const bool drops = (style & 3) != 1; /* CBS_SIMPLE */
        ZineChoice* c = new ZineChoice(x, cy, w, drops && h > 22 ? 22 : h);
        era_choice(c);
        c->tooltip(caption ? caption : "List");
        c->callback(ctrl_cb);
        wid = c;
    } else if (strstr(cls, "msctls_progress32")) {
        Fl_Progress* p = new Fl_Progress(x, cy, w, h);
        era_text(p);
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
        sb->label(label);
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
        era_well(sp, sp->box());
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
        Fl_Box* bx = new Fl_Box(x, cy, w, h, label);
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
        g_sb_panes[i]->resize(x, container->y(), pw, container->h());
        x += pw;
    }
}

void fltk_statusbar_set_parts(int count) {
    Fl_Widget* container = find_statusbar_container();
    if (!container) return;
    for (int i = 0; i < g_sb_pane_count; i++) delete g_sb_panes[i];
    g_sb_pane_count = 0;
    container->copy_label(nullptr);
    if (count <= 0) { container->redraw(); return; }
    Fl_Box** grown = (Fl_Box**)realloc(g_sb_panes, (size_t)count * sizeof(Fl_Box*));
    if (!grown) return;
    g_sb_panes = grown;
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
    Fl_Widget* w = part >= 0 && part < g_sb_pane_count ? g_sb_panes[part] : find_statusbar_container();
    if (w) w->copy_label(text);
}

void fltk_update_control_text(int id, const char* text) {
    CtrlEntry* e = find_ctrl_entry(id);
    if (!e) return;
    Fl_Widget* w = e->widget;
    const bool is_button = dynamic_cast<Fl_Button*>(w) != nullptr;
    const std::string label = ctrl_text(e->cls, is_button, text);
    /* Route by kind, as the web path does (app.js update_control_text): the text
       of a value control is its value, not the tooltip name a screen reader
       speaks (WCAG 4.1.2), and Win32 keeps the text of a list or a tab control
       but never draws it. */
    if (dynamic_cast<Fl_Hold_Browser*>(w) || dynamic_cast<Fl_Tabs*>(w) || dynamic_cast<Fl_Progress*>(w)) return;
    if (dynamic_cast<Fl_Slider*>(w) || dynamic_cast<Fl_Spinner*>(w)) {
        char* end = nullptr;
        const long v = strtol(text, &end, 10);
        if (end != text && !*end) fltk_update_control_value(id, (int)v);
        return;
    }
    if (Fl_Input* in = dynamic_cast<Fl_Input*>(w)) {
        in->value(label.c_str());
        return;
    }
    int year, month, day;
    if (strstr(e->cls, "SysDateTimePick32") && sscanf(text, "%4d-%2d-%2d", &year, &month, &day) != 3) return;
    if (ZineChoice* ch = dynamic_cast<ZineChoice*>(w)) {
        ch->select(label.c_str());
        return;
    }
    /* Button/Static/status bar: the text is the visible caption. A button keeps
       the caption it has: one with no name is invisible to AT (WCAG 4.1.2). */
    if (label[0] || !is_button) w->copy_label(label.c_str());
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

static bool run_button(Fl_Button* b) {
    if (!b || !b->visible() || !b->active()) return false;
    b->do_callback();
    return true;
}

/* Every dialog, the host's own and the guest's. FLTK merely hides a window on
   Escape or by its close box, and gives Enter to nobody: the guest would wait
   for an answer that never comes (WCAG 2.1.1). As in the web dialog, Enter runs
   the focused push button or else `ok`, and Escape and the close box run
   `cancel`. A guest dialog has no `cancel`: it is told IDCANCEL and answers by
   closing the dialog. */
class ZineDialog : public Fl_Window {
public:
    Fl_Button* ok = nullptr;
    Fl_Button* cancel = nullptr;
    Fl_Box* error = nullptr; /* see add_error_slot */

    ZineDialog(int w, int h, const char* title);
    ~ZineDialog() override;
    int handle(int ev) override;
    void dismiss();
    /* Hides the dialog and gives the focus back to the widget that had it: left
       on a hidden dialog, a keyboard user tabs into nothing (WCAG 2.4.3). */
    void close();

private:
    Fl_Widget* back;
};
ZineDialog::ZineDialog(int w, int h, const char* title) : Fl_Window(w, h), back(Fl::focus()) {
    Fl::watch_widget_pointer(back); /* the guest may delete it meanwhile */
    copy_label(title);
    color(sys_face());
    callback([](Fl_Widget* self, void*) { ((ZineDialog*)self)->dismiss(); });
}
ZineDialog::~ZineDialog() { Fl::release_widget_pointer(back); }
int ZineDialog::handle(int ev) {
    if (ev == FL_KEYDOWN && Fl::event_key() == FL_Escape) {
        dismiss();
        return 1;
    }
    if (ev == FL_KEYDOWN && (Fl::event_key() == FL_Enter || Fl::event_key() == FL_KP_Enter)) {
        Fl_Button* push = dynamic_cast<Fl_Button*>(Fl::focus());
        if (dynamic_cast<Fl_Light_Button*>(push)) push = nullptr; /* a check box or radio button */
        /* In a multiline field Enter is a line break. */
        if (!dynamic_cast<Fl_Multiline_Input*>(Fl::focus()) && run_button(push ? push : ok)) return 1;
    }
    return Fl_Window::handle(ev);
}
void ZineDialog::dismiss() {
    if (cancel) run_button(cancel);
    else emit(FLTK_EVT_MENU_CMD, 2, 0);
}
void ZineDialog::close() {
    hide();
    if (back && back->window() && back->window()->shown() && back->visible() && back->active()) back->take_focus();
    else if (g_window && g_window->shown()) g_window->take_focus();
}
static ZineDialog* dialog_of(Fl_Widget* w) { return (ZineDialog*)w->window(); }

/* A fresh host dialog in place of the last one, open for children. */
static ZineDialog* new_host_dialog(ZineDialog*& slot, int w, int h, const char* title) {
    delete slot;
    slot = new ZineDialog(w, h, title);
    add_host_accent(slot);
    return slot;
}
/* The modal ones share a slot: only one is ever open. */
static ZineDialog* new_host_dialog(int w, int h, const char* title) {
    static ZineDialog* slot = nullptr;
    return new_host_dialog(slot, w, h, title);
}

static Fl_Button* add_button(int x, int y, int w, const char* label, Fl_Callback* cb, void* data = nullptr) {
    Fl_Button* b = new Fl_Button(x, y, w, 26, label);
    era_button(b);
    b->callback(cb, data);
    return b;
}

static void add_confirm_cancel(ZineDialog* win, int x, int y, int w, const char* confirm, Fl_Callback* on_confirm,
                               void* data = nullptr) {
    win->ok = add_button(x, y, w, confirm, on_confirm, data);
    win->cancel = add_button(x + w + 10, y, w, "Cancel", [](Fl_Widget* b, void*) {
        emit(FLTK_EVT_CANCEL, 0, 0);
        dialog_of(b)->close();
    });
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
    era_well(in);
    in->tooltip(name);
    in->value(value);
    return in;
}

/* Inline error slot, empty until a bad field needs its fix named in place, as
   the web twins do. */
static void add_error_slot(ZineDialog* win, int x, int y, int w, int h) {
    win->error = new Fl_Box(FL_NO_BOX, x, y, w, h, "");
    era_text(win->error);
    win->error->align(FL_ALIGN_INSIDE | FL_ALIGN_LEFT | FL_ALIGN_TOP);
    win->error->labelcolor(sys_error());
}

static void field_error(Fl_Input* bad, const char* msg) {
    dialog_of(bad)->error->copy_label(msg);
    bad->take_focus();
    bad->insert_position(0);
}
static void clear_field_error(Fl_Widget* field, void*) { dialog_of(field)->error->label(""); }

/* A field for a whole number from `lo` to `hi`. */
struct NumberField { Fl_Input* in; const char* name; int lo, hi; };

static NumberField add_number(int x, int y, int w, const char* name, int value, int lo, int hi) {
    char buf[16];
    snprintf(buf, sizeof(buf), "%d", value < lo ? lo : value > hi ? hi : value);
    return {add_field(x, y, w, name, buf), name, lo, hi};
}

/* Reads the whole field, not atoi's leading digits: "2x" is no page number. */
static bool parse_number(const NumberField& f, int* out) {
    const char* s = f.in->value();
    char* end = nullptr;
    const long v = strtol(s, &end, 10);
    if (end == s || end[strspn(end, " \t")] || v < f.lo || v > f.hi) return false;
    *out = (int)v;
    return true;
}

/* parse_number for a confirmation: a bad value keeps the dialog open and says
   what the field takes, in the words of the web twin. */
static bool read_number(const NumberField& f, int* out) {
    if (parse_number(f, out)) return true;
    char msg[96];
    snprintf(msg, sizeof(msg), "Enter a number from %d to %d for %s.", f.lo, f.hi, f.name);
    field_error(f.in, msg);
    return false;
}

/* Shows the dialog and lands focus on `first`: a modal that never takes focus
   leaves a keyboard user tabbing through the window behind it (WCAG 2.4.3). */
static void show_host_dialog(ZineDialog* win, Fl_Widget* first, bool modal = true) {
    win->end();
    if (modal) win->set_modal();
    else win->set_non_modal();
    win->show();
    first->take_focus();
    Fl::check();
}

/* Message box in the era bevel model, the FLTK twin of the web message box: the
   wrapped text scrolls past its cap, so the buttons stay reachable. Buttons are
   counted from 0; Escape and the close box answer with `cancel_index`. */
int fltk_message_box(const char* title, const char* text, const char* const* labels, int n,
                     int default_index, int cancel_index) {
    static int answer;
    const int btn_w = 80, gap = 8, pad = 12;
    const int w = Fl::w() - 16 < 440 ? Fl::w() - 16 : 440;
    int text_w = w - 2 * pad - Fl::scrollbar_size(), text_h = 0;
    const int wrap_w = text_w;
    fl_font(FL_HELVETICA, kEraTextSize);
    fl_measure(text, text_w, text_h, 0);
    const int cap = Fl::h() - 100 < 240 ? Fl::h() - 100 : 240;
    const int body_h = text_h < cap ? text_h : cap;

    ZineDialog win(w, body_h + 26 + 3 * pad, title);
    add_host_accent(&win);
    /* A word wider than the box scrolls sideways. */
    Fl_Scroll body(pad, pad, w - pad - 4, body_h);
    body.box(FL_FLAT_BOX);
    Fl_Box message(pad, pad, text_w > wrap_w ? text_w : wrap_w, text_h, text);
    era_text(&message);
    message.align(FL_ALIGN_LEFT | FL_ALIGN_TOP | FL_ALIGN_INSIDE | FL_ALIGN_WRAP);
    body.end();
    int x = (w - n * (btn_w + gap) + gap) / 2;
    for (int i = 0; i < n; i++, x += btn_w + gap) {
        Fl_Button* b = add_button(x, body_h + 2 * pad, btn_w, labels[i], [](Fl_Widget* pressed, void* index) {
            answer = (int)(intptr_t)index;
            dialog_of(pressed)->close();
        }, (void*)(intptr_t)i);
        if (i == default_index) win.ok = b;
        if (i == cancel_index) win.cancel = b;
    }
    show_host_dialog(&win, win.ok);
    while (win.shown()) Fl::wait();
    return answer;
}

void fltk_open_color_dialog(unsigned initial) {
    ZineDialog* win = new_host_dialog(320, 220, "Choose Color");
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
    cc->rgb(((initial >> 16) & 0xFF) / 255.0, ((initial >> 8) & 0xFF) / 255.0, (initial & 0xFF) / 255.0);
    add_confirm_cancel(win, 150, 180, 70, "OK", [](Fl_Widget* w, void* d) {
        const Fl_Color_Chooser* ch = (Fl_Color_Chooser*)d;
        const auto channel = [](double v) { return (int)(v * 255.0 + 0.5); };
        emit(FLTK_EVT_COLOR_SEL, (channel(ch->r()) << 16) | (channel(ch->g()) << 8) | channel(ch->b()), 0);
        dialog_of(w)->close();
    }, cc);
    show_host_dialog(win, cc);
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
    ZineChoice* ch = dynamic_cast<ZineChoice*>(wid);
    Fl_Tabs* tabs = dynamic_cast<Fl_Tabs*>(wid);
    if (!lb && !ch && !tabs) return;
    if (lb) lb->clear();
    if (tabs) tabs->clear();
    const char* const end = items + count;
    for (const char* start = items; start < end;) {
        const char* stop = (const char*)memchr(start, '\n', (size_t)(end - start));
        const std::string line(start, stop ? stop : end);
        start = (stop ? stop : end) + 1;
        if (line.empty()) continue;
        if (lb) lb->add(line.c_str());
        if (ch) menu_push(line.c_str(), nullptr, 0, 0);
        if (tabs) {
            Fl_Group* g = new Fl_Group(tabs->x(), tabs->y() + 22, tabs->w(), tabs->h() - 22); /* below the tab row */
            g->copy_label(line.c_str());
            era_text(g);
            g->color(sys_face());
            g->selection_color(sys_face());
            tabs->add(g);
            g->end();
        }
    }
    if (ch) ch->take_entries();
    wid->redraw();
}

void fltk_set_control_checked(int id, int checked) {
    /* The base of both the check and the radio button. */
    if (Fl_Light_Button* lb = dynamic_cast<Fl_Light_Button*>(find_ctrl(id))) lb->value(checked ? 1 : 0);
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

static ZineDialog* g_dialog = nullptr;

static void delete_dialog(void) {
    if (!g_dialog) return;
    delete_ctrls(g_dialog);
    delete g_dialog;
    g_dialog = nullptr;
}

void fltk_show_dialog(const char* title, int cx, int cy) {
    delete_dialog();
    g_dialog = new ZineDialog(dlgToPx((float)cx, DLG_SCALE_X), dlgToPx((float)cy, DLG_SCALE_Y), title);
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
    if (strstr(cls, "Button") && (style & 0xF) == 1 && !g_dialog->ok) g_dialog->ok = (Fl_Button*)w;
}

void fltk_begin_controls(const char* title, int cx, int cy) {
    if (!g_window) return;
    fltk_statusbar_set_parts(0);
    delete_ctrls(g_window);
    if (title && title[0]) fltk_set_title(title);
    fltk_resize_window(dlgToPx((float)cx, DLG_SCALE_X), dlgToPx((float)cy, DLG_SCALE_Y));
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
    if (g_dialog->ok && g_dialog->ok->take_focus()) return;
    for (int i = 0; i < g_dialog->children(); i++) {
        if (g_dialog->child(i)->take_focus()) break;
    }
}

void fltk_close_dialog(void) {
    if (g_dialog) g_dialog->close();
    delete_dialog();
}

/* ─────────────────────────────── clipboard + icon */

void fltk_set_clipboard(const char* text) {
    if (text) Fl::copy(text, (int)strlen(text), 1);
}

void fltk_set_icon(const unsigned char* ico, int len) {
    /* The window keeps a copy. */
    const Fl_ICO_Image img("icon", -1, ico, (size_t)len);
    if (g_window && !img.fail()) g_window->icon(&img);
}

/* ─────────────────────────────── file dialog */

void fltk_open_file_dialog(const char* filters, int is_save) {
    Fl_Native_File_Chooser nc(is_save ? Fl_Native_File_Chooser::BROWSE_SAVE_FILE
                                      : Fl_Native_File_Chooser::BROWSE_FILE);
    nc.title(is_save ? "Save As" : "Open");
    if (filters && filters[0]) nc.filter(filters);

    const bool chosen = nc.show() == 0 && nc.filename() && nc.filename()[0];
    if (chosen) g_cb.file(nc.filename());
    else emit(FLTK_EVT_CANCEL, 0, 0);
}

/* ─────────────────────────────── font dialog */

/* The font FLTK lists for a family and style, or -1. */
static Fl_Font find_font(const char* face, int bold, int italic) {
    char want[160];
    snprintf(want, sizeof(want), "%s%s%s", face, bold ? " bold" : "", italic ? " italic" : "");
    const int count = Fl::set_fonts();
    for (int i = 0; i < count; i++) if (strcasecmp(Fl::get_font_name(i), want) == 0) return i;
    return -1;
}

static ZineChoice*      g_font_choice = nullptr;
static NumberField      g_font_size;
static Fl_Check_Button* g_font_bold   = nullptr;
static Fl_Check_Button* g_font_italic = nullptr;
static Fl_Box*          g_font_preview = nullptr;

static void font_change_cb(Fl_Widget* changed, void*) {
    const Fl_Font font = find_font(g_font_choice->text(), g_font_bold->value(), g_font_italic->value());
    g_font_preview->labelfont(font >= 0 ? font : FL_HELVETICA + (g_font_bold->value() ? FL_BOLD : 0) + (g_font_italic->value() ? FL_ITALIC : 0));
    int points = 0;
    if (parse_number(g_font_size, &points)) {
        g_font_preview->labelsize((points * 96 + 36) / 72); /* in pixels, at 96 dpi */
        clear_field_error(changed, nullptr);
    }
    g_font_preview->redraw();
}

void fltk_open_font_dialog(const char* face, int size, int bold, int italic) {
    ZineDialog* win = new_host_dialog(430, 300, "Choose Font");
    g_font_choice = new ZineChoice(50, 25, 250, 25);
    era_choice(g_font_choice);
    g_font_choice->tooltip("Font");
    bool known = false;
    /* The families: a style is a font of its own here, and the boxes below
       choose it. */
    const int count = Fl::set_fonts();
    for (int i = 0; i < count; i++) {
        int style = 0;
        const char* name = Fl::get_font_name(i, &style);
        if (style) continue;
        menu_push(name, nullptr, 0, 0);
        known = known || strcasecmp(name, face) == 0;
    }
    /* A face this host lacks stays the answer unless the user picks another. */
    if (!known && face[0]) menu_push(face, nullptr, 0, 0);
    g_font_choice->take_entries();
    g_font_choice->value(0);
    g_font_choice->select(face);
    g_font_size = add_number(330, 25, 60, "Size", size >= 1 ? size : 10, 1, 72);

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
    g_font_preview->align(FL_ALIGN_INSIDE | FL_ALIGN_CENTER | FL_ALIGN_CLIP);

    add_error_slot(win, 50, 195, 340, 18);
    add_confirm_cancel(win, 240, 260, 70, "OK", [](Fl_Widget* w, void*) {
        int points = 0;
        if (!read_number(g_font_size, &points)) return;
        g_cb.font(g_font_choice->text(), points, g_font_bold->value(), g_font_italic->value());
        dialog_of(w)->close();
    });
    g_font_choice->callback(font_change_cb);
    g_font_size.in->callback(font_change_cb);
    g_font_size.in->when(FL_WHEN_CHANGED);
    g_font_bold->callback(font_change_cb);
    g_font_italic->callback(font_change_cb);
    font_change_cb(g_font_choice, nullptr);

    show_host_dialog(win, g_font_choice);
}

/* ─────────────────────────────── edit / rich-edit control */

/* FLTK draws a CR as ^M; the renderer puts them back in what the user typed. */
static std::string without_cr(const char* text) {
    std::string out;
    for (; *text; text++) if (*text != '\r') out += *text;
    return out;
}

static Fl_Input* g_edit_input = nullptr;
static bool g_edit_guest_change = false;

/* User-typing callback: syncs the widget text back to the guest buffer
 * (mirrors the web textarea's edit_text message). Guest-driven updates set
 * g_edit_guest_change so they don't echo back. */
static void edit_input_cb(Fl_Widget* w, void*) {
    if (!g_edit_guest_change) g_cb.edit_text(((Fl_Input*)w)->value());
}

void fltk_edit_show(int multiline) {
    if (!g_window) return;
    delete g_edit_input;
    /* Over the whole canvas until the guest sizes it, as on the web. */
    const int w = g_window->w(), h = g_window->h() - MENUBAR_H;
    g_edit_input = multiline ? new Fl_Multiline_Input(0, MENUBAR_H, w, h) : new Fl_Input(0, MENUBAR_H, w, h);
    g_window->add(g_edit_input);
    era_well(g_edit_input);
    /* The web #edit-control default is --font-mono at 13px (win2k.css). */
    g_edit_input->textfont(FL_COURIER);
    g_edit_input->textsize(13);
    /* What the renderer's edit buffer takes; FLTK's own limit is 32767. */
    g_edit_input->maximum_size(65536);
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
    g_edit_input->value(without_cr(text).c_str());
    g_edit_guest_change = false;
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
    g_edit_guest_change = true;
    g_edit_input->replace(g_edit_input->insert_position(), g_edit_input->mark(), without_cr(text).c_str());
    g_edit_guest_change = false;
}

/* ─────────────────────────────── print dialog */

static NumberField g_print_from, g_print_to, g_print_copies;

void fltk_open_print_dialog(int from_page, int to_page, int min_page, int max_page, int copies) {
    /* A guest that leaves the limits 0 has none: the fields are 16-bit. */
    const int lo = min_page > 0 ? min_page : 1, hi = max_page >= lo ? max_page : 65535;
    ZineDialog* win = new_host_dialog(300, 168, "Print");
    add_caption(10, 12, 60, 25, "Pages:", FL_ALIGN_RIGHT);
    g_print_from = add_number(80, 12, 40, "From page", from_page, lo, hi);
    g_print_to = add_number(140, 12, 40, "To page", to_page < from_page ? from_page : to_page, lo, hi);
    add_caption(122, 12, 16, 25, "-", FL_ALIGN_CENTER);
    add_caption(10, 50, 60, 25, "Copies:", FL_ALIGN_RIGHT);
    g_print_copies = add_number(80, 50, 40, "Copies", copies, 1, 999);
    add_error_slot(win, 10, 82, 280, 16);
    add_confirm_cancel(win, 110, 122, 80, "Print", [](Fl_Widget* w, void*) {
        int from, to, count;
        if (!read_number(g_print_from, &from) || !read_number(g_print_to, &to)) return;
        if (to < from) { field_error(g_print_to.in, "The \"To\" page cannot be before the \"From\" page."); return; }
        if (!read_number(g_print_copies, &count)) return;
        g_cb.print(from, to, count);
        dialog_of(w)->close();
    });
    show_host_dialog(win, g_print_from.in);
}

/* ─────────────────────────────── find / replace dialog (modeless) */

static Fl_Input* g_find_input = nullptr;
static Fl_Input* g_repl_input = nullptr;
static Fl_Check_Button* g_find_match = nullptr;
static Fl_Round_Button* g_find_up = nullptr;

static void find_cb(Fl_Widget*, void* data) {
    const char* action = (const char*)data;
    /* Empty search: keep the dialog open and name it inline, instead of
       posting a no-op the user cannot distinguish from a failed search, as
       the web twin does. Close always passes. */
    if (strcmp(action, "close") != 0 && !g_find_input->value()[0]) {
        field_error(g_find_input, "Type text to find.");
        return;
    }
    clear_field_error(g_find_input, nullptr);
    g_cb.find(action, g_find_input->value(), g_repl_input ? g_repl_input->value() : "",
              g_find_match->value(), g_find_up->value() ? 0 : 1);
}

static ZineDialog* g_find_window = nullptr;

void fltk_close_find_dialog(void) {
    if (g_find_window) g_find_window->close();
    delete g_find_window;
    g_find_window = nullptr;
}

void fltk_open_find_dialog(const char* find_text, const char* replace_text, int is_replace) {
    const int W = 360;
    const int H = is_replace ? 208 : 148;
    new_host_dialog(g_find_window, W, H, is_replace ? "Replace" : "Find");

    add_caption(10, 14, 60, 25, "Find:", FL_ALIGN_RIGHT);
    g_find_input = add_field(80, 14, 250, "Find what", find_text);
    g_find_input->callback(clear_field_error);
    g_find_input->when(FL_WHEN_CHANGED);
    add_error_slot(g_find_window, 80, 40, 250, 16);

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
    g_find_window->ok = add_button(210, by, 80, "Find Next", find_cb, (void*)"find_next");
    g_find_window->cancel = add_button(295, by, 55, "Close", find_cb, (void*)"close");
    show_host_dialog(g_find_window, g_find_input, false);
}

/* ─────────────────────────────── page setup dialog */

static NumberField g_ps_margins[4]; /* left, top, right, bottom */
static Fl_Check_Button* g_ps_landscape = nullptr;
static int g_ps_paper_w = 0;
static int g_ps_paper_h = 0;

void fltk_open_page_setup_dialog(int left, int top, int right, int bottom, int paper_w, int paper_h, int orientation, const char* units) {
    /* The dialog does not change the paper; US Letter when the guest names none. */
    g_ps_paper_w = paper_w > 0 ? paper_w : 8500;
    g_ps_paper_h = paper_h > 0 ? paper_h : 11000;
    ZineDialog* win = new_host_dialog(320, 228, "Page Setup");

    /* The web twin names the unit ("Margins (0.001 in):"); margins typed
       without it are guesses at the guest's scale. */
    char margin_title[64];
    snprintf(margin_title, sizeof(margin_title), units[0] ? "Margins (%s):" : "Margins:", units);
    add_caption(10, 10, 300, 18, margin_title, FL_ALIGN_LEFT);
    static const char* const names[4][2] = {{"Left:", "Left margin"}, {"Top:", "Top margin"}, {"Right:", "Right margin"}, {"Bottom:", "Bottom margin"}};
    const int values[4] = {left, top, right, bottom};
    for (int i = 0; i < 4; i++) {
        const int x = i % 2 ? 150 : 10, y = i < 2 ? 34 : 66;
        add_caption(x, y, 60, 25, names[i][0], FL_ALIGN_RIGHT);
        g_ps_margins[i] = add_number(x + 68, y, 60, names[i][1], values[i], 0, 999999);
    }

    g_ps_landscape = new Fl_Check_Button(10, 100, 120, 22, "Landscape");
    era_text(g_ps_landscape);
    g_ps_landscape->value(orientation ? 1 : 0);

    add_error_slot(win, 10, 128, 300, 16);
    add_confirm_cancel(win, 110, 183, 80, "OK", [](Fl_Widget* w, void*) {
        int m[4];
        for (int i = 0; i < 4; i++) if (!read_number(g_ps_margins[i], &m[i])) return;
        g_cb.page_setup(m[0], m[1], m[2], m[3], g_ps_paper_w, g_ps_paper_h, g_ps_landscape->value());
        dialog_of(w)->close();
    });
    show_host_dialog(win, g_ps_margins[0].in);
}
