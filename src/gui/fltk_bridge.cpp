/*
 * C-callable FLTK 1.4 bridge for fltk_ui.zig. Covers windows, framebuffer
 * blits, the menu bar, dialogs, and threading.
 */

#include <FL/Fl.H>
#include <FL/Fl_Box.H>
#include <FL/Fl_Button.H>
#include <FL/Fl_Check_Button.H>
#include <FL/Fl_Color_Chooser.H>
#include <FL/Fl_Double_Window.H>
#include <FL/Fl_Hold_Browser.H>
#include <FL/Fl_ICO_Image.H>
#include <FL/Fl_Image_Surface.H>
#include <FL/Fl_Input.H>
#include <FL/Fl_Menu_Item.H>
#include <FL/Fl_Progress.H>
#include <FL/Fl_RGB_Image.H>
#include <FL/Fl_Scroll.H>
#include <FL/Fl_Scrollbar.H>
#include <FL/Fl_Slider.H>
#include <FL/Fl_SVG_Image.H>
#include <FL/Fl_Text_Editor.H>
#include <FL/Fl_Tooltip.H>
#include <FL/fl_ask.H>
#include <FL/fl_draw.H>
#include <FL/fl_utf8.h>
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstring>
#include <memory>
#include <string>
#include <vector>
#include <cstdlib>
#include <cstdio>
#include <cstdint>
#include <strings.h>
#include <climits>
#include <typeinfo>
#include <unistd.h>

#include "fltk_bridge.h"

/* ───────────────────────────────────────────────── theme */

/* Every color of this file and its sizes; only offsets inside one widget or dialog
 * stand in the code that draws it. FLTK loads no CSS, so the system colors repeat
 * the tokens of the stylesheets by name (--sys-face is sys_face), with the values
 * of Windows 2000. In the 0xRRGGBB00 form FLTK takes a color as it is; below 0x100
 * a number is an index into its palette, where 0 is black. */
enum SysColor : Fl_Color {
    sys_face        = 0xD4D0C800,
    sys_hilight     = 0xFFFFFF00,
    sys_light       = 0xD4D0C800,
    sys_shadow      = 0x80808000,
    sys_dk_shadow   = 0x40404000,
    sys_text        = 0x00000000,
    sys_gray_text   = 0x80808000, /* over a copy in sys_hilight, one pixel down and right */
    sys_window      = 0xFFFFFF00,
    sys_window_text = 0x00000000,
    sys_frame       = 0x00000000,
    sys_sel         = 0x0A246A00,
    sys_sel_text    = 0xFFFFFF00,
    sys_sel_focus   = 0xF5DB9500, /* a focus rectangle inverts the selection under it */
    sys_menu        = 0xD4D0C800,
    sys_menu_text   = 0x00000000,
    sys_hot         = 0x00008000, /* a link */
    sys_error       = 0x9E000000, /* not a system color: text about a refused field */

    /* Not drawn here: the window manager has the desktop and the captions, and no
       tooltip shows; the calendar has the colors of one caption. */
    sys_desktop     = 0x3A6EA500,
    sys_title       = 0x0A246A00,
    sys_title_grad  = 0xA6CAF000,
    sys_title_text  = 0xFFFFFF00,
    sys_ititle      = 0x80808000,
    sys_ititle_grad = 0xC0C0C000,
    sys_ititle_text = 0xD4D0C800,
    sys_info        = 0xFFFFE100,
    sys_info_text   = 0x00000000
};

/* The inks of the Zine mark and the radio button, by letter. */
struct Ink { char letter; Fl_Color color; };
static const Ink inks[] = {
    {'K', 0x00000000}, {'G', sys_shadow}, {'F', sys_light}, {'W', sys_hilight}, {'D', sys_dk_shadow},
    {'N', 0x0A246A00}, {'A', 0x1E428400}, {'B', 0x3A6EA500}, {'7', 0x6A9CCF00}, {'S', 0xA6CAF000},
    {'g', 0x8BAC0F00}, {'+', 0xC0DC4000}, {'8', 0x64800A00}, {'9', 0xECF8A000}, {'H', 0x445C0400},
    {'*', 0x26360000},
};

/* The choices of the Color dialog, as 0xRRGGBB: BASIC_COLORS of dialogs.js. */
static const int swatch_count = 48, swatch_columns = 8;
static const unsigned basic_colors[swatch_count] = {
    0xFF8080, 0xFFFF80, 0x80FF80, 0x00FF80, 0x80FFFF, 0x0080FF, 0xFF80C0, 0xFF80FF,
    0xFF0000, 0xFFFF00, 0x80FF00, 0x00FF40, 0x00FFFF, 0x0080C0, 0x8080C0, 0xFF00FF,
    0x804040, 0xFF8040, 0x00FF00, 0x008080, 0x004080, 0x8080FF, 0x800040, 0xFF0080,
    0x800000, 0xFF8000, 0x008000, 0x008040, 0x0000FF, 0x0000A0, 0x800080, 0x8000FF,
    0x400000, 0x804000, 0x004000, 0x004040, 0x000080, 0x000040, 0x400040, 0x400080,
    0x000000, 0x808000, 0x808040, 0x808080, 0x408080, 0xC0C0C0, 0x400040, 0xFFFFFF,
};

/* --font-ui and --font-mono. FLTK takes the first family of the list that the host has; macOS has
   Tahoma. */
#ifdef __APPLE__
static const char font_ui[] = "Tahoma";
static const char font_mono[] = "Monaco";
static const char font_serif[] = "Times New Roman";
#else
static const char font_ui[] = "Tahoma,DejaVu Sans Condensed,Verdana,DejaVu Sans,sans";
static const char font_mono[] = "Lucida Console,Consolas,DejaVu Sans Mono,Noto Sans Mono,monospace";
static const char font_serif[] = "Times New Roman,Liberation Serif,DejaVu Serif,serif";
#endif

/* Pixels. */
static const int font_size = 11; /* 8pt at 96 DPI */
static const int mono_size = 13; /* in the guest's text editor */
static const int icon_size = 32;
static const int scrollbar_w = 16;
static const int menubar_h = 19; /* a line above the titles */
static const int menu_row_h = 17, menu_rule_h = 9;
static const int menu_frame = 3; /* the edge of a menu, and a pixel beside it */
static const int menu_gutter = 17; /* left of the text for the check mark, right of it for the arrow */
static const int menu_accel_gap = 16;
static const int menu_scroll_h = 10; /* of the arrows of a menu higher than the screen */
static const int statusbar_h = 20, grip_w = 16;
static const int check_w = 13, radio_w = 12, check_text_x = 18;
static const int combo_h = 22;
static const int list_header_h = 17, cell_side = 6; /* a list view's header, and the space beside the text of its cells */
static const int tree_branch_w = 20, tree_indent = 19; /* left of the names, and of those one level down */
static const int block_w = 8, block_pitch = 10; /* of a progress bar */
static const int thumb_w = 11, thumb_h = 21; /* of a trackbar */
static const int menu_arrow_w = 9; /* right of the picture of a toolbar button */
static const int split_w = 13;     /* the arrow of one that is a button of its own */
static const int swatch_w = 18, swatch_h = 16, swatch_pitch_x = 26, swatch_pitch_y = 22;
/* The host dialogs, as in dialogs.css. */
static const int dialog_margin = 11, dialog_gap = 6;
static const int button_w = 75, button_h = 23, edit_h = 21;
static const int line_h = 13; /* of a line in the font of the UI, and of a row in a list box */
static const int group_top = 17, group_side = 8; /* from the edge of a group box to what is in it */
static const int message_w = 440, message_h = 18 * line_h; /* of the text of a message box, at most */

/* ───────────────────────────────────────────────── globals */

/* The titles of the menus; those under the pointer rise. */
class ZineMenuBar : public Fl_Widget {
public:
    Fl_Menu_Item* shown = nullptr; /* the entries */

    explicit ZineMenuBar(int w) : Fl_Widget(0, 0, w, menubar_h) {}
    ~ZineMenuBar() override;
    int handle(int event) override;
    /* Takes the entries, once an open menu has closed. */
    void set(Fl_Menu_Item* items);
    /* The title at `index`, or null, and where it stands. */
    const Fl_Menu_Item* title(int index, int& left, int& width) const;
    /* The one at `at`, -1 for none. */
    int title_at(int at) const;
    /* The title of the open menu, -1 for none. */
    int sunken() const { return open; }
    void sink(int title) { open = title; redraw(); }
    /* Takes a picture to show over the titles, or null. */
    void cover(Fl_RGB_Image* image) { delete over; over = image; redraw(); }
    /* The icon and the buttons of a maximized window, at the ends. */
    void hold(bool shown, Fl_RGB_Image* icon, bool can_close, bool can_minimize);

protected:
    void draw() override;

private:
    int title_of_key() const;
    void rise(int title) { if (title != raised) { raised = title; redraw(); } }
    int raised = -1, open = -1;
    Fl_Menu_Item* next = nullptr;
    Fl_RGB_Image* over = nullptr;
    bool holds = false, closes = false, minimizes = false;
    Fl_RGB_Image* child_icon = nullptr;
    int pressed = -1; /* the button that went down */
    bool sunk = false; /* with the pointer still on it */
    bool works(int button) const { return button == 0 ? closes : button != 2 || minimizes; }
    int button_x(int button) const { return x() + w() - 18 * (button + 1) + (button == 2 ? 2 : 0); }
    int button_y() const { return y() + (h() - 14) / 2; }
    int button_at(int left, int top) const;
};

static Fl_Double_Window* g_window  = nullptr;
static ZineMenuBar*      g_menubar = nullptr;
static Fl_Box*           g_canvas  = nullptr;
static Fl_RGB_Image*     g_image   = nullptr;
static unsigned char*    g_imgbuf  = nullptr;   /* owned copy of BGRA pixels */
static int               g_img_w   = 0;
static int               g_img_h   = 0;
static Fl_RGB_Image*     g_app_icon = nullptr;  /* the guest's own, at most 32x32 */
static bool              g_sizing  = false;     /* see size_window */
static int               g_asked_w = 0, g_asked_h = 0;

static fltk_callbacks    g_cb;

/* Guest-control registry (filled by register_ctrl far below): the
   window's key guard reads it, so the storage is declared here. */
struct CtrlEntry { int id; Fl_Widget* widget; char cls[64]; Fl_Color ground; Fl_Boxtype box; };
static CtrlEntry* g_ctrls = nullptr;
static int g_ctrl_count = 0;
static int g_ctrl_cap = 0;

/* The widget as a T, or null unless T is its exact class. dynamic_cast fails
   here: zig links libc++, and the type data of FLTK's own classes, bases of
   T, comes from the C++ library that FLTK was built with. */
template <class T> static T* as(Fl_Widget* w) {
    return w && typeid(*w) == typeid(T) ? static_cast<T*>(w) : nullptr;
}

/* ───────────────────────────────────────────────── the look */

static void draw_frame(int x, int y, int w, int h, Fl_Color top_left, Fl_Color bottom_right) {
    fl_rectf(x, y, w, 1, top_left);
    fl_rectf(x, y, 1, h, top_left);
    fl_rectf(x, y + h - 1, w, 1, bottom_right);
    fl_rectf(x + w - 1, y, 1, h, bottom_right);
}

/* The 3D edges, named as in win2k.css. The light comes from the top left. */
static void edge_raised(int x, int y, int w, int h) { draw_frame(x, y, w, h, sys_hilight, sys_shadow); }
static void edge_sunken(int x, int y, int w, int h) { draw_frame(x, y, w, h, sys_shadow, sys_hilight); }
static void edge_etched(int x, int y, int w, int h) {
    edge_sunken(x, y, w, h);
    edge_raised(x + 1, y + 1, w - 2, h - 2);
}
/* For a widget that others stand on and that has just drawn itself alone. */
static void redraw_above(const Fl_Widget* w) {
    const Fl_Group* const group = w->parent();
    if (!group || group->damage() & ~FL_DAMAGE_CHILD) return;
    for (int i = group->find(w) + 1; i < group->children(); i++) {
        Fl_Widget* const over = group->child(i);
        if (over->visible() && over->x() < w->x() + w->w() && over->x() + over->w() > w->x() && over->y() < w->y() + w->h() && over->y() + over->h() > w->y()) over->redraw();
    }
}

static void edge_button(int x, int y, int w, int h) {
    draw_frame(x, y, w, h, sys_hilight, sys_dk_shadow);
    draw_frame(x + 1, y + 1, w - 2, h - 2, sys_light, sys_shadow);
}
static void edge_window(int x, int y, int w, int h) {
    draw_frame(x, y, w, h, sys_light, sys_dk_shadow);
    edge_raised(x + 1, y + 1, w - 2, h - 2);
}
static void edge_well(int x, int y, int w, int h) {
    edge_sunken(x, y, w, h);
    draw_frame(x + 1, y + 1, w - 2, h - 2, sys_dk_shadow, sys_light);
}
/* The well of a field whose text was refused, as .win2k-edit[aria-invalid]. */
static void edge_refused(int x, int y, int w, int h) {
    edge_well(x, y, w, h);
    draw_frame(x, y, w, h, sys_error, sys_error);
}

template <void (*edge)(int, int, int, int)> static void draw_edge_frame(int x, int y, int w, int h, Fl_Color) {
    edge(x, y, w, h);
}
template <void (*edge)(int, int, int, int)> static void draw_edge_box(int x, int y, int w, int h, Fl_Color c) {
    fl_rectf(x, y, w, h, c);
    edge(x, y, w, h);
}

/* The line around a drop-down list. */
static void edge_line(int x, int y, int w, int h) { draw_frame(x, y, w, h, sys_frame, sys_frame); }

/* The well of an edit box, with a margin of a pixel for the text. */
static const Fl_Boxtype kEditBox    = FL_FREE_BOXTYPE;
static const Fl_Boxtype kRefusedBox = (Fl_Boxtype)(FL_FREE_BOXTYPE + 6);
static const Fl_Boxtype kLinesBox   = (Fl_Boxtype)(FL_FREE_BOXTYPE + 7); /* of ZineEditor, which adds 3px to its left */
static const Fl_Boxtype kReportBox  = (Fl_Boxtype)(FL_FREE_BOXTYPE + 8); /* a well with the header of a list view in it */
static const Fl_Boxtype kInnerBox   = (Fl_Boxtype)(FL_FREE_BOXTYPE + 9); /* a field inside the well of a combo box */
/* kLinesBox with room for a vertical scroll bar (+1), a horizontal one (+2) or both. */
static const Fl_Boxtype kBarredBox  = (Fl_Boxtype)(FL_FREE_BOXTYPE + 10);
static const Fl_Boxtype kTrackBox   = (Fl_Boxtype)(FL_FREE_BOXTYPE + 3);
/* An odd number: fl_down() of it, which FLTK draws, is the same box. */
static const Fl_Boxtype kThumbBox   = (Fl_Boxtype)((FL_FREE_BOXTYPE + 4) | 1);

/* The track of a scroll bar: face and white, pixel by pixel. */
static void draw_track(int x, int y, int w, int h, Fl_Color c) {
    static const int kTile = 32;
    static Fl_RGB_Image* tiles[2] = {nullptr, nullptr};
    const bool pressed = c == sys_text;
    Fl_RGB_Image*& tile = tiles[pressed];
    if (!tile) {
        unsigned char* rgb = new unsigned char[kTile * kTile * 3];
        for (int i = 0; i < kTile * kTile; i++) {
            const Fl_Color light = (i + i / kTile) % 2 ? sys_face : sys_hilight;
            const Fl_Color dot = pressed ? ~light : light;
            for (int channel = 0; channel < 3; channel++) rgb[i * 3 + channel] = (unsigned char)(dot >> (24 - 8 * channel));
        }
        tile = new Fl_RGB_Image(rgb, kTile, kTile, 3);
    }
    fl_push_clip(x, y, w, h);
    for (int top = y - y % kTile; top < y + h; top += kTile) {
        for (int left = x - x % kTile; left < x + w; left += kTile) tile->draw(left, top);
    }
    fl_pop_clip();
}

/* fl_draw hands over a line, then its mnemonic as a "_" at the letter. That glyph is
   blurred and starts left of the letter, so a line as wide as the letter stands in. */
static const char* g_line = nullptr;
static int g_line_len = 0, g_line_x = 0, g_line_y = 0;
static bool g_underline = false, g_strike_out = false; /* the font of the label has it */
static void draw_line(const char* text, int len, int x, int y) {
    if (!g_line || g_line_y != y) {
        fl_draw(text, len, x, y);
        const int width = g_underline || g_strike_out ? (int)(fl_width(text, len) + 0.5) : 0;
        if (g_underline) fl_rectf(x, y + 2, width, 1);
        if (g_strike_out) fl_rectf(x, y - (fl_height() - fl_descent()) / 3, width, 1);
        g_line = text;
        g_line_len = len;
        g_line_x = x;
        g_line_y = y;
        return;
    }
    int at = 0;
    while (at < g_line_len && g_line_x + (int)fl_width(g_line, at) < x) at += std::max(1, fl_utf8len1(g_line[at]));
    fl_rectf(x, y + 2, at < g_line_len ? (int)(fl_width(g_line + at, fl_utf8len1(g_line[at])) + 0.5) : 1, 1);
}

/* Draws the lines of a label. At a fractional scale of the screen a line is up to a
   pixel taller than FLTK says, so only the sides are cut to the box. */
static void draw_lines(const char* text, int x, int y, int w, int h, Fl_Align align, Fl_Image* image = nullptr) {
    if (align & FL_ALIGN_CLIP) fl_push_clip(x, y - 1, w, h + 2);
    g_line = nullptr;
    fl_draw(text, x, y, w, h, align, draw_line, image, 0);
    if (align & FL_ALIGN_CLIP) fl_pop_clip();
}

/* From one line of text to the next, in the font of the UI or in one of the guest. */
static int line_height(Fl_Font font, int size) { return font == FL_HELVETICA && size == font_size ? line_h : fl_height(font, size); }

/* Text clipped to its box, in the era face unless told otherwise. */
static void draw_text(const char* text, int x, int y, int w, int h, Fl_Align align, Fl_Color color, bool enabled = true,
                      Fl_Font font = FL_HELVETICA, int size = font_size) {
    fl_font(font, size);
    align |= FL_ALIGN_CLIP;
    if (!enabled) {
        fl_color(sys_hilight);
        draw_lines(text, x + 1, y + 1, w, h, align);
    }
    fl_color(enabled ? color : sys_gray_text);
    draw_lines(text, x, y, w, h, align);
}

/* FLTK tells a label the state of its widget by the color alone: that of the text
   averaged with gray when disabled. */
static bool label_enabled(const Fl_Label* o) { return o->color != fl_inactive(sys_text); }

/* Stands in for a color the guest gave the label of a disabled widget. */
class LabelInk {
public:
    LabelInk(Fl_Widget* w) : widget(w), given(w->labelcolor()) { if (!w->active_r()) w->labelcolor(sys_text); }
    ~LabelInk() { widget->labelcolor(given); }
private:
    Fl_Widget* widget;
    Fl_Color given;
};

/* FLTK's normal label reads '@' as the start of a drawing symbol and drops the
   text after it; a guest's "user@host" is text. */
static const Fl_Labeltype kPlainLabel = FL_FREE_LABELTYPE;
static void draw_plain_label(const Fl_Label* o, int x, int y, int w, int h, Fl_Align align) {
    fl_font(o->font, o->size);
    const bool enabled = label_enabled(o);
    if (!enabled) {
        fl_color(sys_hilight);
        draw_lines(o->value, x + 1, y + 1, w, h, align);
    }
    fl_color(enabled ? o->color : sys_gray_text);
    draw_lines(o->value, x, y, w, h, align, o->image);
}
static void measure_plain_label(const Fl_Label* o, int& w, int& h) {
    fl_font(o->font, o->size);
    fl_measure(o->value, w, h, 0);
}

/* RGBA images of one size, one after another. */
static std::vector<std::unique_ptr<Fl_RGB_Image>> pictures_of(int width, int height, const unsigned char* rgba, int len) {
    std::vector<std::unique_ptr<Fl_RGB_Image>> made;
    const size_t each = (size_t)width * (size_t)height * 4;
    for (size_t at = 0; each && at + each <= (size_t)len; at += each) {
        unsigned char* const pixels = new unsigned char[each];
        memcpy(pixels, rgba + at, each);
        made.emplace_back(new Fl_RGB_Image(pixels, width, height, 4));
        made.back()->alloc_array = 1;
    }
    return made;
}

/* The 7x7 check mark. */
static void draw_check_mark(int x, int y, Fl_Color c) {
    static const int top[7] = {2, 3, 4, 3, 2, 1, 0};
    for (int i = 0; i < 7; i++) fl_rectf(x + i, y + top[i], 1, 3, c);
}

/* The glyphs of caption buttons, in a button of 16 by 14, by the commands of theirs. */
struct CaptionGlyph { int command, x, y; const char* rows[9]; };
static const CaptionGlyph kCaptionGlyphs[] = {
    {0xF060, 4, 3, {"##....##", ".##..##.", "..####..", "...##...", "..####..", ".##..##.", "##....##", "", ""}},
    {0xF120, 3, 2, {"..######", "..######", "..#....#", "######.#", "######.#", "#....###", "#....#..", "#....#..", "######.."}},
    {0xF020, 4, 9, {"######", "######", "", "", "", "", "", "", ""}},
    {0xF030, 3, 2, {"#########", "#########", "#.......#", "#.......#", "#.......#", "#.......#", "#.......#", "#.......#", "#########"}},
};
static void draw_caption_glyph(const CaptionGlyph& glyph, int x, int y, Fl_Color c) {
    for (int row = 0; row < 9; row++) for (int i = 0; glyph.rows[row][i]; i++) if (glyph.rows[row][i] == '#') fl_rectf(x + glyph.x + i, y + glyph.y + row, 1, 1, c);
}
static void draw_caption_button(const CaptionGlyph& glyph, int x, int y, bool down, bool enabled) {
    fl_rectf(x, y, 16, 14, sys_face);
    if (down) {
        draw_frame(x, y, 16, 14, sys_dk_shadow, sys_hilight);
        draw_frame(x + 1, y + 1, 14, 12, sys_shadow, sys_light);
    } else edge_button(x, y, 16, 14);
    if (!enabled) draw_caption_glyph(glyph, x + 1, y + 1, sys_hilight);
    draw_caption_glyph(glyph, x + down, y + down, enabled ? sys_text : sys_gray_text);
}

enum Direction { kUp, kDown, kLeft, kRight };

static void draw_arrowhead(int x, int y, Direction to, int rows, Fl_Color c) {
    for (int row = 0; row < rows; row++) {
        const int half = to == kUp || to == kLeft ? row : rows - 1 - row;
        if (to == kUp || to == kDown) fl_rectf(x + rows - 1 - half, y + row, 2 * half + 1, 1, c);
        else fl_rectf(x + row, y + rows - 1 - half, 1, 2 * half + 1, c);
    }
}

static void set_look(void) {
    Fl::scheme("none");
    Fl::set_color(FL_BACKGROUND_COLOR, sys_face);
    Fl::set_color(FL_BACKGROUND2_COLOR, sys_window);
    Fl::set_color(FL_FOREGROUND_COLOR, sys_text);
    Fl::set_color(FL_SELECTION_COLOR, sys_sel);
    Fl::set_color(FL_INACTIVE_COLOR, sys_gray_text);
    Fl::set_font(FL_HELVETICA, font_ui);
    Fl::set_font(FL_COURIER, font_mono);
    Fl::set_labeltype(kPlainLabel, draw_plain_label, measure_plain_label);

    Fl::set_boxtype(FL_UP_BOX, draw_edge_box<edge_button>, 2, 2, 4, 4);
    Fl::set_boxtype(FL_UP_FRAME, draw_edge_frame<edge_button>, 2, 2, 4, 4);
    Fl::set_boxtype(FL_DOWN_BOX, draw_edge_box<edge_well>, 2, 2, 4, 4);
    Fl::set_boxtype(FL_DOWN_FRAME, draw_edge_frame<edge_well>, 2, 2, 4, 4);
    Fl::set_boxtype(FL_THIN_UP_BOX, draw_edge_box<edge_raised>, 1, 1, 2, 2);
    Fl::set_boxtype(FL_THIN_UP_FRAME, draw_edge_frame<edge_raised>, 1, 1, 2, 2);
    Fl::set_boxtype(FL_THIN_DOWN_BOX, draw_edge_box<edge_sunken>, 1, 1, 2, 2);
    Fl::set_boxtype(FL_THIN_DOWN_FRAME, draw_edge_frame<edge_sunken>, 1, 1, 2, 2);
    Fl::set_boxtype(FL_ENGRAVED_BOX, draw_edge_box<edge_etched>, 2, 2, 4, 4);
    Fl::set_boxtype(FL_ENGRAVED_FRAME, draw_edge_frame<edge_etched>, 2, 2, 4, 4);
    Fl::set_boxtype(kEditBox, draw_edge_box<edge_well>, 3, 2, 6, 4);
    Fl::set_boxtype(kInnerBox, fl_rectf, 1, 0, 2, 0);
    Fl::set_boxtype(kRefusedBox, draw_edge_box<edge_refused>, 3, 2, 6, 4);
    Fl::set_boxtype(kLinesBox, draw_edge_box<edge_well>, 1, 2, 3, 4);
    for (int bars = 1; bars < 4; bars++) {
        Fl::set_boxtype((Fl_Boxtype)(kBarredBox + bars), draw_edge_box<edge_well>, 1, 2,
                        (uchar)(3 + (bars & 1 ? scrollbar_w : 0)), (uchar)(4 + (bars & 2 ? scrollbar_w : 0)));
    }
    Fl::set_boxtype(kReportBox, draw_edge_box<edge_well>, 2, 2 + list_header_h, 4, 4 + list_header_h);
    Fl::set_boxtype(kTrackBox, draw_track, 0, 0, 0, 0);
    Fl::set_boxtype(kThumbBox, draw_edge_box<edge_window>, 2, 2, 4, 4);
    Fl::scrollbar_size(scrollbar_w);

    /* FLTK shows a widget's tooltip under the pointer. The tooltips here are the
       names of the widgets (see the comments on WCAG 4.1.2), as aria-label is in
       the web twin, which shows nothing either. */
    Fl_Tooltip::disable();
}

/* Text of a widget in the era face; FLTK's own default is 14px. */
static void era_text(Fl_Widget* w) {
    w->labeltype(kPlainLabel);
    w->labelfont(FL_HELVETICA);
    w->labelsize(font_size);
}
/* The sunken well of a field or a list. */
template <class W> static void era_well(W* w, Fl_Boxtype box = FL_DOWN_BOX) {
    w->textfont(FL_HELVETICA);
    w->textsize(font_size);
    w->textcolor(sys_window_text);
    w->box(box);
    w->color(sys_window);
    w->selection_color(sys_sel);
}

/* ───────────────────────────────────────── caret */

/* The caret of the field with the focus blinks; what the user does there shows it again. */
constexpr double kCaretBlink = 0.53;
static struct { const Fl_Widget* in; int x, y, h; } g_caret;
static bool g_caret_on = true;

static void turn_caret(bool on) {
    if (g_caret_on == on) return;
    g_caret_on = on;
    if (Fl::focus() && Fl::focus() == g_caret.in) Fl::focus()->damage(FL_DAMAGE_EXPOSE, g_caret.x, g_caret.y, 1, g_caret.h);
}
static void blink(void*) {
    if (Fl::focus() != g_caret.in) return;
    turn_caret(!g_caret_on);
    Fl::repeat_timeout(kCaretBlink, blink);
}
/* For the start of handle(). */
static void wake_caret(int event) {
    if (event != FL_FOCUS && event != FL_KEYBOARD && event != FL_PUSH && event != FL_DRAG && event != FL_RELEASE) return;
    turn_caret(true);
    Fl::remove_timeout(blink);
    Fl::add_timeout(kCaretBlink, blink);
}
/* For draw() of the widget with the focus. */
static void draw_caret(const Fl_Widget* in, int x, int y, int h) {
    if (g_caret.in != in) Fl::remove_timeout(blink), Fl::add_timeout(kCaretBlink, blink);
    g_caret.in = in;
    g_caret.x = x;
    g_caret.y = y;
    g_caret.h = h;
    if (g_caret_on) fl_rectf(x, y, 1, h, sys_window_text);
}

/* What stands for a letter of a password; the header with it is FLTK's own. */
class Fl_Screen_Driver { public: static int secret_input_character; };

/* What FLTK keeps to itself: how far a field is scrolled, and the widget with the focus,
   by which it colors a selection. */
template <int Fl_Input_::*scroll> struct ScrollOf {
    friend int scroll_of(const Fl_Input_& field) { return field.*scroll; }
};
int scroll_of(const Fl_Input_& field);
template struct ScrollOf<&Fl_Input_::xscroll_>;
template <Fl_Widget** slot> struct FocusSlot {
    friend Fl_Widget*& focus_slot() { return *slot; }
};
Fl_Widget*& focus_slot();
template struct FocusSlot<&Fl::focus_>;

/* ───────────────────────────────────────── pictures */

/* The Zine mark for the title bar, one of the inks a pixel: favicon.svg and the 32px
 * `zine` of ICON_ROWS. */
static const char kMark16[] =
    "GGGGGGGGGGGGGGGK"
    "GNNNNNNNNBBBSSSK"
    "GNNNNNNNNBBBSSSK"
    "GWWWWWWWWWWWWWWK"
    "GW+gggggggggg8WK"
    "GW888888gggg8HWK"
    "GWWWWWWWggg8WWWK"
    "GWWWWWWWgg88WWWK"
    "GWWWWWggg8WWWWWK"
    "GWWWWWgg88WWWWWK"
    "GWWWggg8WWWWWWWK"
    "GWWWggg8WWWWWWWK"
    "GW+gggggggggg8WK"
    "GW88888888888HWK"
    "GWWWWWWWWWWWWWWK"
    "KKKKKKKKKKKKKKKK";
static const char kMark32[] =
    "GGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGK"
    "GWWWWWWWWWWWWWWWWWWWWWWWWWWWWWGK"
    "GWNNNNNNNNAAAABABBBB7B7777SSSSGK"
    "GWNNNNNNNNNANAABABBBBWW7WW7WWSGK"
    "GWNNNNNNNNAAAABABBBB7WW7WWSWWSGK"
    "GWNNNNNNNNNANAABABBBB7B7777S7SGK"
    "GWWWWWWWWWWWWWWWWWWWWWWWWWWWWWGK"
    "GWWW888888888888888888888888WWGK"
    "GWW89++++++++++++++++++++++g*WGK"
    "GWW8+gggggggggggggggggggggg8*WGK"
    "GWW8+gggggggggggggggggggggg8*WGK"
    "GWW8g88888888888gggggggg888H*WGK"
    "GWWW************+gggggg8****WWGK"
    "GWWWWWWWWWWWWWW8+gggggg8*WWWWWGK"
    "GWWWWWWWWWWWWWW8+gggggg8*WWWWWGK"
    "GWWWWWWWWWWW8888+ggg888H*WWWWWGK"
    "GWWWWWWWWWW89+++ggg8****WWWWWWGK"
    "GWWWWWWWWWW8+gggggg8*WWWWWWWWWGK"
    "GWWWWWWWWWW8+gggggg8*WWWWWWWWWGK"
    "GWWWWWWW8888+ggg888H*WWWWWWWWWGK"
    "GWWWWWW89+++ggg8****WWWWWWWWWWGK"
    "GWWWWWW8+gggggg8*WWWWWWWWWWWWWGK"
    "GWWWWWW8+gggggg8*WWWWWWWWWWWWWGK"
    "GWWW8888+gggggg8*88888888888WWGK"
    "GWW89+++gggggggg+++++++++++g*WGK"
    "GWW8+gggggggggggggggggggggg8*WGK"
    "GWW8+gggggggggggggggggggggg8*WGK"
    "GWW8g8888888888888888888888H*WGK"
    "GWWW************************WWGK"
    "GWWWWWWWWWWWWWWWWWWWWWWWWWWWWWGK"
    "GGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGK"
    "KKKKKKKKKKKKKKKKKKKKKKKKKKKKKKKK";

/* The icons of the message boxes and of a program without one, from win2kcss. */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wc23-extensions"
static const char kErrorSvg[] = {
#embed "win2kcss/icons/error.svg"
    , 0};
static const char kQuestionSvg[] = {
#embed "win2kcss/icons/question.svg"
    , 0};
static const char kWarningSvg[] = {
#embed "win2kcss/icons/warning.svg"
    , 0};
static const char kInfoSvg[] = {
#embed "win2kcss/icons/info.svg"
    , 0};
static const char kProgramSvg[] = {
#embed "win2kcss/icons/program.svg"
    , 0};
#pragma clang diagnostic pop

/* 0xRRGGBBAA of a letter; a dot is clear. */
static unsigned ink(char letter) {
    for (const Ink& i : inks) if (i.letter == letter) return i.color | 0xFF;
    return 0;
}

/* The icon lives as long as the program. */
static Fl_RGB_Image* new_icon(const char* source) {
    std::string svg(source);
    /* FLTK takes a gradient's fractions of the shape for pixels, but knows percentages. */
    for (size_t tag = svg.find("Gradient "); tag != std::string::npos; tag = svg.find("Gradient ", tag + 1)) {
        if (svg.find("userSpaceOnUse", tag) < svg.find('>', tag)) continue;
        for (const char* name : {" x1=\"", " y1=\"", " x2=\"", " y2=\"", " cx=\"", " cy=\"", " r=\"", " fx=\"", " fy=\""}) {
            const size_t found = svg.find(name, tag);
            if (found > svg.find('>', tag)) continue;
            const size_t from = found + strlen(name);
            svg.replace(from, svg.find('"', from) - from, std::to_string((int)(atof(&svg[from]) * 100 + 0.5)) + "%");
        }
    }
    return new Fl_SVG_Image(nullptr, svg.c_str());
}

/* The program's icon, or the one for programs without. */
static Fl_RGB_Image* program_icon() {
    static Fl_RGB_Image* const no_icon = new_icon(kProgramSvg);
    return g_app_icon ? g_app_icon : no_icon;
}

/* The picture lives as long as the program. */
static Fl_RGB_Image* new_picture(const char* rows, int size) {
    unsigned char* rgba = new unsigned char[(size_t)(size * size) * 4];
    for (int i = 0; i < size * size; i++) {
        for (int channel = 0; channel < 4; channel++) rgba[i * 4 + channel] = (unsigned char)(ink(rows[i]) >> (24 - 8 * channel));
    }
    return new Fl_RGB_Image(rgba, size, size, 4);
}

/* Room beside and below the client area for scroll bars. */
static int g_beside = 0, g_below = 0;

/* What the bar takes from the window: nothing while the guest has no menu. */
static int bar_h(void) { return g_menubar && g_menubar->visible() ? menubar_h : 0; }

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

/* A keystroke aimed at a host control belongs to that control, not the guest,
   as in the web twin's isUiInputTarget guard: forwarding Tab or the arrows from
   a focused spinbutton/listbox/button to the guest leaves focus trapped there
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

/* The keys the guest was told are down. It hears of the end of each, wherever the focus
   is by then. */
static bool g_told_down[256];
static void emit_key(int vk, bool down) {
    if (!vk || (!down && !g_told_down[vk])) return;
    g_told_down[vk] = down;
    emit(down ? FLTK_EVT_KEY_DOWN : FLTK_EVT_KEY_UP, vk, 0);
}
/* The key of this event has been told already. */
static bool g_key_sent = false;
static void end_keys(void) { for (int vk = 1; vk < 256; vk++) emit_key(vk, false); }

/* Reports a pointer event in a client area that starts at `top`, clamped below
   the menu bar. */
static void emit_mouse(int type, int top) {
    const int y = Fl::event_y() - top;
    emit(type, Fl::event_x(), y < 0 ? 0 : y);
}

/* Reports a press or a release of a button Win32 has a message for; `left` is
   the event of the left button. */
static void emit_button(int left, int top) {
    const int button = Fl::event_button();
    if (button >= FL_LEFT_MOUSE && button <= FL_RIGHT_MOUSE) emit_mouse(left + 2 * (button - FL_LEFT_MOUSE), top);
}

/* Where the pointer went down, for the arrow of a scroll bar held there. */
static int g_press_x = 0, g_press_y = 0;
static void note_press(void) {
    g_press_x = Fl::event_x();
    g_press_y = Fl::event_y();
}

/* ───────────────────────────────────────── cursor of the guest */

/* Those of Windows that FLTK lacks: X is black, a dot white. */
struct CursorArt { int id, hot_x, hot_y; const char* rows[20]; };
static const CursorArt kCursorArt[] = {
    {32516, 4, 0, { /* IDC_UPARROW */
        "    X    ", "   X.X   ", "  X...X  ", " X.....X ", "X.......X", "XXXX.XXXX", "   X.X   ", "   X.X   ", "   X.X   ", "   X.X   ",
        "   X.X   ", "   X.X   ", "   X.X   ", "   X.X   ", "   X.X   ", "   X.X   ", "   X.X   ", "   XXX   ", nullptr}},
    {32648, 9, 9, { /* IDC_NO */
        "      .......      ", "    ...XXXXX...    ", "   ..XXXXXXXXX..   ", "  ..XXX.....XXX..  ", " ..XXXX..  ...XX.. ", " .XX.XXX..   ..XX. ",
        "..XX..XXX..   .XX..", ".XX. ..XXX..  ..XX.", ".XX.  ..XXX..  .XX.", ".XX.   ..XXX.. .XX.", ".XX.    ..XXX...XX.", ".XX..    ..XXX..XX.",
        "..XX.     ..XXXXX..", " .XX..     ..XXXX. ", " ..XX...    ..XX.. ", "  ..XXX.....XXX..  ", "   ..XXXXXXXXX..   ", "    ...XXXXX...    ", "      .......      ", nullptr}},
    {32650, 0, 0, { /* IDC_APPSTARTING */
        "X           XXXXXXXXXXX", "XX          X.........X", "X.X         XXXXXXXXXXX", "X..X         X.......X ", "X...X        X.X.X.X.X ", "X....X       X..X.X..X ",
        "X.....X       X..X..X  ", "X......X       X...X   ", "X.......X      X.X.X   ", "X........X    X..X..X  ", "X.....XXXXX  X...X...X ", "X..X..X      X..X.X..X ",
        "X.X X..X     X.X.X.X.X ", "XX  X..X    XXXXXXXXXXX", "X    X..X   X.........X", "     X..X   XXXXXXXXXXX", "      XX               ", nullptr}},
};

static int g_cursor = 32512; /* an IDC_* number, 0 for none, -1 for the picture */
static Fl_RGB_Image* g_cursor_picture = nullptr;
static int g_cursor_x = 0, g_cursor_y = 0; /* the pixel of the picture that points */
static const Fl_Window* g_cursor_on = nullptr; /* the window that shows it */
static void show_cursor(Fl_Window* window);

static Fl_RGB_Image* picture_of(const CursorArt& art) {
    const int w = (int)strlen(art.rows[0]);
    int h = 0;
    while (art.rows[h]) h++;
    unsigned char* const rgba = new unsigned char[(size_t)(w * h * 4)];
    for (int i = 0; i < w * h; i++) {
        const char c = art.rows[i / w][i % w];
        memset(rgba + i * 4, c == '.' ? 255 : 0, 3);
        rgba[i * 4 + 3] = c == ' ' ? 0 : 255;
    }
    Fl_RGB_Image* const image = new Fl_RGB_Image(rgba, w, h, 4);
    image->alloc_array = 1;
    return image;
}

static Fl_Cursor cursor_shape(int id) {
    switch (id) {
        case 0: return FL_CURSOR_NONE;
        case 32513: return FL_CURSOR_INSERT; /* IDC_IBEAM */
        case 32514: return FL_CURSOR_WAIT;
        case 32515: return FL_CURSOR_CROSS;
        case 32642: return FL_CURSOR_NWSE;
        case 32643: return FL_CURSOR_NESW;
        case 32644: return FL_CURSOR_WE;
        case 32645: return FL_CURSOR_NS;
        case 32646: return FL_CURSOR_MOVE; /* IDC_SIZEALL */
        case 32649: return FL_CURSOR_HAND;
        case 32651: return FL_CURSOR_HELP;
        default: return FL_CURSOR_DEFAULT;
    }
}

/* An hourglass is there over the controls too. */
static bool is_hourglass(void) { return g_cursor == 32514 || g_cursor == 32650; }

static void put_cursor(Fl_Window* window) {
    if (g_cursor_picture) window->cursor(g_cursor_picture, g_cursor_x, g_cursor_y);
    else window->cursor(cursor_shape(g_cursor));
}

/* ───────────────────────────────────────── custom window */

static void layout_statusbar(void);

/*
 * Subclass Fl_Double_Window to intercept keyboard and window events
 * and forward them to the Zig callback.
 */
class ZineWindow : public Fl_Double_Window {
protected:
    void draw() override;

public:
    ZineWindow(int w, int h, const char* t = nullptr)
        : Fl_Double_Window(w, h, t) {}

    /* Defined out of line so the vtable is emitted once, in this translation
     * unit. */
    ~ZineWindow() override;

    int handle(int event) override {
        switch (event) {
            case FL_KEYBOARD:
            case FL_KEYUP: {
                const int vk = fltk_key_to_vk(Fl::event_key());
                if (event == FL_KEYUP) emit_key(vk, false);
                if (host_control_has_focus()) break;
                if (event == FL_KEYBOARD) emit_key(vk, true);
                /* A key nobody took comes back as a shortcut: Alt and a letter open
                   a menu or go to a control. */
                return event == FL_KEYUP || !(Fl::event_state() & FL_ALT);
            }
            case FL_SHORTCUT: {
                /* A key the control with the focus has no use for can stand for a command
                   of the guest. */
                const int vk = fltk_key_to_vk(Fl::event_key());
                /* FLTK would go to the next control for Enter. */
                if (vk != 0x0D && Fl_Double_Window::handle(event)) return 1;
                if (g_key_sent) return 1;
                if (!vk || Fl::event_alt() || !host_control_has_focus()) return 0;
                emit_key(vk, true);
                return 1;
            }
            case FL_UNFOCUS:
                end_keys();
                break;
            /* The menu bar and the controls are children of this window and
               only see what it hands them. A press or a wheel turn they do not
               take is the guest's, as is every move. */
            case FL_PUSH:
                note_press();
                if (Fl_Double_Window::handle(event)) return 1;
                Fl::focus(this);
                emit_button(FLTK_EVT_LDOWN, bar_h());
                return 1;
            case FL_RELEASE:
                emit_button(FLTK_EVT_LUP, bar_h());
                return 1;
            case FL_ENTER:
                Fl_Double_Window::handle(event);
                show_cursor(this);
                return 1;
            case FL_MOVE:
                Fl_Double_Window::handle(event);
                show_cursor(this);
                emit_mouse(FLTK_EVT_MOVE, bar_h());
                return 1;
            case FL_DRAG:
                emit_mouse(FLTK_EVT_MOVE, bar_h());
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
        if (g_menubar) g_menubar->size(w - g_menubar->x(), menubar_h);
        if (g_canvas)  g_canvas->resize(0, bar_h(), w - g_beside, h - bar_h() - g_below);
        layout_statusbar();
        if (!g_sizing) emit(FLTK_EVT_RESIZE, w - g_beside, h - bar_h() - g_below);
    }
};

ZineWindow::~ZineWindow() = default;

void ZineWindow::draw() {
    /* What stands on a control that draws alone is drawn again. */
    if (!(damage() & ~FL_DAMAGE_CHILD)) for (int i = 0; i + 1 < children(); i++) if (child(i)->damage()) redraw_above(child(i));
    Fl_Double_Window::draw();
}

/* The guest's framebuffer. A frame of another size than the window starts at the
   corner, where the guest counts from. Fl_Box insets a left-aligned image 3px,
   which would put the picture beside the controls and the mouse. */
class ZineCanvas : public Fl_Box {
public:
    ZineCanvas(int w, int h) : Fl_Box(0, 0, w, h) {}
    ~ZineCanvas() override;
    void draw() override;
    /* The caret that the guest made, over its picture; none with a height of 0. */
    void set_caret(int left, int top, int width, int height);

private:
    int caret_x = 0, caret_y = 0, caret_w = 0, caret_h = 0;
    bool caret_on = false;
    void draw_caret_box();
    static void blink_cb(void* self);
};

ZineCanvas::~ZineCanvas() { Fl::remove_timeout(blink_cb, this); }

void ZineCanvas::draw() {
    draw_box();
    if (!image()) return;
    fl_push_clip(x(), y(), w(), h());
    image()->draw(x(), y());
    if (caret_on) draw_caret_box();
    fl_pop_clip();
}

/* The pixels under it, inverted. */
void ZineCanvas::draw_caret_box() {
    const int left = std::max(caret_x, 0), top = std::max(caret_y, 0);
    const int width = std::min(caret_x + caret_w, image()->data_w()) - left, height = std::min(caret_y + caret_h, image()->data_h()) - top;
    if (width <= 0 || height <= 0 || image()->count() != 1) return;
    std::vector<unsigned char> inverted;
    for (int row = top; row < top + height; row++) {
        const unsigned char* pixel = (const unsigned char*)image()->data()[0] + ((size_t)row * (size_t)image()->data_w() + (size_t)left) * 4;
        for (int i = 0; i < width; i++, pixel += 4) for (int part = 0; part < 3; part++) inverted.push_back((unsigned char)~pixel[part]);
    }
    fl_draw_image(inverted.data(), x() + left, y() + top, width, height);
}

void ZineCanvas::blink_cb(void* self) {
    ZineCanvas* const canvas = (ZineCanvas*)self;
    canvas->caret_on = !canvas->caret_on;
    canvas->damage(FL_DAMAGE_EXPOSE, canvas->x() + canvas->caret_x, canvas->y() + canvas->caret_y, canvas->caret_w, canvas->caret_h);
    Fl::repeat_timeout(kCaretBlink, blink_cb, self);
}

void ZineCanvas::set_caret(int left, int top, int width, int height) {
    if (caret_h) damage(FL_DAMAGE_EXPOSE, x() + caret_x, y() + caret_y, caret_w, caret_h);
    caret_x = left;
    caret_y = top;
    caret_w = width;
    caret_h = height;
    caret_on = height > 0;
    Fl::remove_timeout(blink_cb, this);
    if (!caret_on) return;
    damage(FL_DAMAGE_EXPOSE, x() + caret_x, y() + caret_y, caret_w, caret_h);
    Fl::add_timeout(kCaretBlink, blink_cb, this);
}

/* A window with a caption inside that of the guest, as in fltk_set_layers. It holds the
   controls in it and shows its part of the guest's picture, so neither the controls behind
   it nor its own past its edges show. */
class ZinePane : public Fl_Group {
public:
    ZinePane() : Fl_Group(0, 0, 0, 0) {
        end();
        resizable(nullptr);
    }
    ~ZinePane() override;
    void place(const int* outer, const int* inner);
    int handle(int event) override;
    /* The guest moves the controls itself. */
    void resize(int left, int top, int width, int height) override { Fl_Widget::resize(left, top, width, height); }

protected:
    void draw() override;

private:
    int inside[4] = {0, 0, 0, 0};
};
ZinePane::~ZinePane() = default;

void ZinePane::place(const int* outer, const int* inner) {
    resize(outer[0], outer[1] + bar_h(), outer[2], outer[3]);
    for (int i = 0; i < 4; i++) inside[i] = inner[i] + (i == 1 ? bar_h() : 0);
}

int ZinePane::handle(int event) {
    switch (event) {
        case FL_PUSH:
            if (Fl::event_inside(inside[0], inside[1], inside[2], inside[3]) && Fl_Group::handle(event)) return 1;
            Fl::focus(g_window);
            emit_button(FLTK_EVT_LDOWN, bar_h());
            return 1;
        case FL_DRAG:
            emit_mouse(FLTK_EVT_MOVE, bar_h());
            return 1;
        case FL_RELEASE:
            emit_button(FLTK_EVT_LUP, bar_h());
            return 1;
        case FL_MOUSEWHEEL:
            if (!Fl_Group::handle(event) && Fl::event_dy()) emit(FLTK_EVT_WHEEL, -120 * Fl::event_dy(), 0);
            return 1;
        case FL_ENTER:
        case FL_MOVE:
            Fl_Group::handle(event);
            return 1;
        default:
            return Fl_Group::handle(event);
    }
}

void ZinePane::draw() {
    ZineCanvas* const canvas = as<ZineCanvas>(g_canvas);
    if (canvas && damage() & ~FL_DAMAGE_CHILD) {
        fl_push_clip(x(), y(), w(), h());
        canvas->draw();
        fl_pop_clip();
    }
    fl_push_clip(inside[0], inside[1], inside[2], inside[3]);
    draw_children();
    fl_pop_clip();
}

/* From the back to the front. */
static std::vector<ZinePane*>& panes(void) {
    static std::vector<ZinePane*>* const list = new std::vector<ZinePane*>();
    return *list;
}

/* A widget whose menu or list is open. What the guest deletes meanwhile goes when it closes. */
struct OpenMenu;
static OpenMenu* g_open_menu = nullptr;
struct OpenMenu {
    const Fl_Widget* const widget;
    OpenMenu* const before = g_open_menu;
    std::vector<Fl_Widget*> orphans;

    explicit OpenMenu(const Fl_Widget* of) : widget(of) { g_open_menu = this; }
    ~OpenMenu() {
        g_open_menu = before;
        for (Fl_Widget* orphan : orphans) {
            if (before) before->orphans.push_back(orphan);
            else Fl::delete_widget(orphan);
        }
    }
};
static bool has_open_menu(const Fl_Widget* widget) {
    for (const OpenMenu* open = g_open_menu; open; open = open->before) if (widget->contains(open->widget)) return true;
    return false;
}

/* Deletes a widget, or takes it off the screen until its menu closes. */
static void discard(Fl_Widget* widget) {
    if (!has_open_menu(widget)) {
        delete widget;
        return;
    }
    if (widget->parent()) widget->parent()->remove(widget);
    widget->hide();
    g_open_menu->orphans.push_back(widget);
}

static void free_menu(Fl_Menu_Item* items) {
    if (!items) return;
    for (int i = items->size(); i--;) free((void*)items[i].text);
    free(items);
}

/* ───────────────────────────────────────── popups */

#ifdef FLTK_USE_WAYLAND
extern FL_EXPORT struct wl_display* fl_wl_display();
static bool on_wayland(void) { return fl_wl_display() != nullptr; }
#else
static bool on_wayland(void) { return false; }
#endif

/* A window in front of the others, without a frame. */
class ZinePopup : public Fl_Double_Window {
public:
    ZinePopup() : Fl_Double_Window(1, 1) {
        end();
        set_override();
        if (on_wayland()) {
            set_flag(POPUP); /* FLTK takes one that is a menu window too for its own */
        } else {
            set_menu_window();
            set_modal(); /* over a dialog on macOS */
        }
    }
    ~ZinePopup() override;
    /* Shows it at (x, y) of `over`, or at `other_x` or `other_y` where the screen ends. */
    void open(Fl_Window* over, int x, int y, int other_x, int other_y);
};
ZinePopup::~ZinePopup() = default;

void ZinePopup::open(Fl_Window* over, int x, int y, int other_x, int other_y) {
    if (on_wayland()) {
        /* FLTK opens it relative to the window under the pointer, two pixels down. The
           compositor keeps it on the screen. */
        position(x, y - 2);
        if (!Fl::belowmouse() || Fl::belowmouse()->top_window() != over) Fl::belowmouse(over);
        show();
        return;
    }
    const int over_x = over->x_root(), over_y = over->y_root();
    int left, top, width, height;
    Fl::screen_xywh(left, top, width, height, over_x + x, over_y + y);
    const auto fit = [](int at, int other, int size, int start, int room) {
        return std::max(start, std::min(at + size > start + room ? other : at, start + room - size));
    };
    position(fit(over_x + x, over_x + other_x, w(), left, width), fit(over_y + y, over_y + other_y, h(), top, height));
    show();
}

/* A tip: text in a window that takes no input. */
class ZineTip : public ZinePopup {
public:
    ZineTip(Fl_Window* over, const std::string& text, int x, int y);
    ~ZineTip() override;

protected:
    void draw() override;

private:
    const std::string shown;
};
ZineTip::~ZineTip() = default;

/* For the pointer at (x, y) of `over`. */
ZineTip::ZineTip(Fl_Window* over, const std::string& text, int x, int y) : shown(text) {
    int width = 0, height = 0;
    clear_modal_states();
    if (!on_wayland()) set_tooltip_window();
    fl_font(FL_HELVETICA, font_size);
    fl_measure(shown.c_str(), width, height, 0);
    size(width + 8, line_h * (1 + (int)std::count(shown.begin(), shown.end(), '\n')) + 5);
    open(over, x, y + 20, x, y - 4 - h());
}

void ZineTip::draw() {
    fl_rectf(0, 0, w(), h(), sys_info);
    draw_frame(0, 0, w(), h(), sys_info_text, sys_info_text);
    for (size_t at = 0, row = 0; at <= shown.size(); row++) {
        const size_t end = std::min(shown.find('\n', at), shown.size());
        draw_text(shown.substr(at, end - at).c_str(), 4, 2 + line_h * (int)row, w() - 5, line_h, FL_ALIGN_LEFT, sys_info_text);
        at = end + 1;
    }
}

/* The tip and what it is for: a part of a window, that the pointer is in. */
static struct {
    ZineTip* window = nullptr;
    const Fl_Window* over = nullptr;
    int x = 0, y = 0, w = 0, h = 0;
    bool past = false; /* another tip was just there */
} g_tip;
static struct { Fl_Window* window; int x, y; } g_rest; /* where the pointer is */
static const double kTipRest = 0.5, kTipAgain = 0.1, kTipStay = 5.0;
static void pointer_rests(void*);

static void hide_tip(void* = nullptr) {
    Fl::remove_timeout(hide_tip);
    if (!g_tip.window) return;
    g_tip.window->hide();
    Fl::delete_widget(g_tip.window);
    g_tip.window = nullptr;
}

static bool pointer_in_tip_area(void) {
    return g_tip.over && g_rest.window == g_tip.over && g_rest.x >= g_tip.x && g_rest.y >= g_tip.y && g_rest.x < g_tip.x + g_tip.w && g_rest.y < g_tip.y + g_tip.h;
}

/* Shows `text` at the pointer, while that is in the part of `g_rest.window`. */
static void show_tip(int x, int y, int w, int h, const std::string& text) {
    hide_tip();
    g_tip.over = g_rest.window;
    g_tip.x = x;
    g_tip.y = y;
    g_tip.w = w;
    g_tip.h = h;
    if (text.empty() || !pointer_in_tip_area()) return;
    g_tip.window = new ZineTip(g_rest.window, text, g_rest.x, g_rest.y);
    Fl::add_timeout(kTipStay, hide_tip);
}

/* A tip goes with the first press or key, and when the pointer leaves what it is for. */
static void watch_pointer(int event, Fl_Window* window) {
    switch (event) {
        case FL_ENTER: case FL_MOVE: {
            if (g_rest.window == window && g_rest.x == Fl::event_x() && g_rest.y == Fl::event_y()) return;
            g_rest = {window, Fl::event_x(), Fl::event_y()};
            if (pointer_in_tip_area() || Fl::event_buttons()) return;
            const bool soon = g_tip.window;
            hide_tip();
            g_tip.over = nullptr;
            Fl::remove_timeout(pointer_rests);
            Fl::add_timeout(soon ? kTipAgain : kTipRest, pointer_rests);
            return;
        }
        case FL_LEAVE:
            if (window == g_rest.window) {
                g_rest.window = nullptr;
                g_tip.over = nullptr;
            }
            [[clang::fallthrough]];
        case FL_PUSH: case FL_MOUSEWHEEL: case FL_KEYBOARD: case FL_UNFOCUS: case FL_HIDE: case FL_CLOSE:
            Fl::remove_timeout(pointer_rests);
            hide_tip();
            return;
        default: return;
    }
}

/* The popups of a menu or a list. From begin() to close() all input is theirs. */
class Popups {
public:
    virtual ~Popups();

protected:
    static const int kOwner = -1, kElsewhere = -2;
    std::vector<std::unique_ptr<ZinePopup>> windows; /* each opened from the one before */
    Fl_Window* owner = nullptr; /* the first was opened from it */
    bool running = false;
    bool pressed = false; /* a button went down since: its release chooses */

    /* The pointer at (x, y) of a window, by its index or kOwner. False for a press that
       closes the popups and is for what is under it. */
    virtual bool point(int event, int window, int x, int y) = 0;
    /* A key. */
    virtual void type() = 0;

    void begin(Fl_Window* from);
    void wait();
    void close();
    /* Closes those from the one at `count` on. */
    void keep(size_t count) { while (windows.size() > count) windows.pop_back(); }
    /* Whether this release ends more than the click that opened the first. */
    bool chooses() const { return pressed || !Fl::event_is_click(); }
    /* The pointer in the window at `index`, also outside of it. */
    int pointer_x(int index) const { return at_x - origin(index, true); }
    int pointer_y(int index) const { return at_y - origin(index, false); }

private:
    int at_x = 0, at_y = 0; /* the pointer: on the screen, or from the owner on Wayland */
    int origin(int index, bool across) const;
    int find(int event, const Fl_Window* window);
    static int dispatch(int event, Fl_Window* window);
};
static Popups* g_popups = nullptr; /* that have the input */
static int guest_dispatch(int event, Fl_Window* window);
Popups::~Popups() = default;

/* Where a window starts, as at_x and at_y. */
int Popups::origin(int index, bool across) const {
    if (!on_wayland()) {
        const Fl_Window* const window = index < 0 ? owner : windows[(size_t)index].get();
        return across ? window->x_root() : window->y_root();
    }
    int start = 0;
    for (int i = 0; i <= index; i++) start += across ? windows[(size_t)i]->x() : windows[(size_t)i]->y() + 2;
    return start;
}

/* The window under the pointer. While a button is down Wayland reports each move to the
   window of the press. */
int Popups::find(int event, const Fl_Window* window) {
    const int x = Fl::event_x(), y = Fl::event_y();
    int from = window == owner ? kOwner : kElsewhere;
    for (size_t i = 0; i < windows.size(); i++) if (windows[i].get() == window) from = (int)i;
    if (from == kElsewhere) return kElsewhere;
    at_x = origin(from, true) + x;
    at_y = origin(from, false) + y;
    if (from >= 0 && event != FL_RELEASE && x >= 0 && y >= 0 && x < window->w() && y < window->h()) return from;
    for (int i = (int)windows.size() - 1; i >= kOwner; i--) {
        const Fl_Window* const other = i < 0 ? owner : windows[(size_t)i].get();
        if (pointer_x(i) >= 0 && pointer_x(i) < other->w() && pointer_y(i) >= 0 && pointer_y(i) < other->h()) return i;
    }
    return kElsewhere;
}

int Popups::dispatch(int event, Fl_Window* window) {
    Popups* const popups = g_popups;
    switch (event) {
        case FL_ENTER: event = FL_MOVE; [[clang::fallthrough]];
        case FL_PUSH:
        case FL_MOVE:
        case FL_DRAG:
        case FL_RELEASE:
        case FL_MOUSEWHEEL: {
            const int over = popups->find(event, window);
            const bool taken = popups->point(event, over, over == kElsewhere ? 0 : popups->pointer_x(over), over == kElsewhere ? 0 : popups->pointer_y(over));
            if (event == FL_PUSH) popups->pressed = true;
            if (taken) return 1;
            popups->close();
            const int x = Fl::event_x(), y = Fl::event_y();
            return x >= 0 && y >= 0 && x < window->w() && y < window->h() ? Fl::handle_(event, window) : 1;
        }
        case FL_KEYBOARD:
        case FL_SHORTCUT: popups->type(); return 1;
        case FL_LEAVE: return 1;
        case FL_CLOSE: popups->close(); break;
        case FL_UNFOCUS:
            if (on_wayland()) popups->close(); /* to another program: X11 sends its presses here */
            break;
        default: break;
    }
    return Fl::handle_(event, window);
}

void Popups::begin(Fl_Window* from) {
    Fl_Group::current(nullptr);
    watch_pointer(FL_PUSH, from);
    owner = from;
    owner->cursor(FL_CURSOR_DEFAULT);
    running = true;
    g_popups = this;
    Fl::event_dispatch(dispatch);
    if (!on_wayland()) Fl::grab(owner);
}

void Popups::wait() {
    while (running) {
        Fl::wait();
        for (const auto& window : windows) if (!window->shown()) close(); /* by the compositor */
    }
}

void Popups::close() {
    if (!running) return;
    running = false;
    for (size_t i = windows.size(); i--;) windows[i]->hide();
    Fl::event_dispatch(guest_dispatch);
    g_popups = nullptr;
    if (!on_wayland()) Fl::grab(nullptr);
    /* FLTK saw no release, and nothing the pointer left. */
    Fl::pushed(nullptr);
    Fl::belowmouse(nullptr);
}

/* ───────────────────────────────────────── menu windows */

/* fl_draw and fl_measure take an '&' for the mark of the next letter in here. */
struct Mnemonics {
    const char before = fl_draw_shortcut;
    Mnemonics() { fl_draw_shortcut = 1; }
    ~Mnemonics() { fl_draw_shortcut = before; }
};

static int menu_text_w(const std::string& text, Fl_Font font = FL_HELVETICA) {
    const Mnemonics marked;
    int width = 0, height = 0;
    fl_font(font, font_size);
    fl_measure(text.c_str(), width, height, 0);
    return width;
}

/* An entry of a menu reads "Name\tCtrl+N". */
static std::string menu_name(const Fl_Menu_Item* item) { return std::string(item->text, strcspn(item->text, "\t")); }
static const char* menu_accel(const Fl_Menu_Item* item) {
    const char* const tab = strchr(item->text, '\t');
    return tab ? tab + 1 : "";
}

/* The letter that chooses an entry, in lower case. */
static unsigned first_letter(const char* text) {
    int length = 0;
    return *text ? (unsigned)fl_tolower(fl_utf8decode(text, text + strlen(text), &length)) : 0;
}
static unsigned menu_letter(const Fl_Menu_Item* item) {
    const unsigned marked = Fl_Widget::label_shortcut(item->text);
    return marked ? (unsigned)fl_tolower(marked) : first_letter(item->text);
}

static Fl_Font menu_font(const Fl_Menu_Item* item);

/* FLTK's own menus have rows of one height. */
class ZineMenu : public ZinePopup {
public:
    int marked = -1; /* the row in the highlight */
    int opened = -1; /* the one whose submenu is open */

    /* The entries from `first` on, in a window up to `most_h` high. */
    ZineMenu(const Fl_Menu_Item* first, int most_h);
    ~ZineMenu() override;
    int count() const { return (int)rows.size(); }
    const Fl_Menu_Item* item(int row) const { return row < 0 ? nullptr : rows[(size_t)row].item; }
    /* Its top edge in the window. */
    int top_of(int row) const { return list_y() + rows[(size_t)row].top - scrolled; }
    /* The row at (x, y), -1 for none. */
    int row_at(int x, int y) const;
    /* -1 above the entries that show, 1 below them, where the pointer scrolls. */
    int edge_at(int y) const { return !tall() ? 0 : y < list_y() ? -1 : y >= list_y() + list_h() ? 1 : 0; }
    void mark(int row);
    void reveal(int row);
    void scroll(int by);

protected:
    void draw() override;

private:
    struct Row { const Fl_Menu_Item* item; int top; };
    std::vector<Row> rows;
    int accel_w = 0, whole = 0, scrolled = 0;
    bool tall() const { return whole > h() - 2 * menu_frame; }
    int list_y() const { return menu_frame + (tall() ? menu_scroll_h : 0); }
    int list_h() const { return h() - 2 * list_y(); }
    void draw_row(const Row& row, bool selected) const;
};
ZineMenu::~ZineMenu() = default;

ZineMenu::ZineMenu(const Fl_Menu_Item* first, int most_h) {
    int name_w = 0, both_w = 0;
    for (const Fl_Menu_Item* item = first; item->text; item = item->next()) {
        rows.push_back({item, whole});
        whole += menu_row_h + (item->flags & FL_MENU_DIVIDER ? menu_rule_h : 0);
        const int own = menu_text_w(menu_name(item), menu_font(item));
        name_w = std::max(name_w, own);
        if (!*menu_accel(item)) continue;
        both_w = std::max(both_w, own);
        accel_w = std::max(accel_w, menu_text_w(menu_accel(item), menu_font(item)));
    }
    if (accel_w) both_w += menu_accel_gap + accel_w;
    size(2 * (menu_frame + menu_gutter) + std::max(name_w, both_w), std::min(whole + 2 * menu_frame, most_h));
}

int ZineMenu::row_at(int x, int y) const {
    if (x < menu_frame || x >= w() - menu_frame || y < list_y() || y >= list_y() + list_h()) return -1;
    for (int row = 0; row < count(); row++) if (y >= top_of(row) && y < top_of(row) + menu_row_h) return row;
    return -1;
}
void ZineMenu::mark(int row) {
    if (row != marked) redraw();
    marked = row;
}
void ZineMenu::scroll(int by) {
    const int to = std::max(0, std::min(scrolled + by, whole - list_h()));
    if (to != scrolled) redraw();
    scrolled = to;
}
void ZineMenu::reveal(int row) {
    if (top_of(row) < list_y()) scroll(top_of(row) - list_y());
    else if (top_of(row) + menu_row_h > list_y() + list_h()) scroll(top_of(row) + menu_row_h - list_y() - list_h());
}

void ZineMenu::draw_row(const Row& row, bool selected) const {
    const Fl_Menu_Item* const item = row.item;
    const int left = menu_frame, top = list_y() + row.top - scrolled, right = w() - menu_frame;
    const bool enabled = item->active() != 0, etched = !enabled && !selected;
    const Fl_Color ink = !enabled ? sys_gray_text : selected ? sys_sel_text : sys_menu_text;
    if (selected) fl_rectf(left, top, right - left, menu_row_h, sys_sel);
    for (int light = etched; light >= 0; light--) {
        const Fl_Color tint = light ? (Fl_Color)sys_hilight : ink;
        if (item->flags & FL_MENU_VALUE) {
            if (item->flags & FL_MENU_RADIO) {
                fl_rectf(left + 7 + light, top + 6 + light, 2, 4, tint);
                fl_rectf(left + 6 + light, top + 7 + light, 4, 2, tint);
            } else {
                draw_check_mark(left + 5 + light, top + 5 + light, tint);
            }
        }
        if (item->submenu()) draw_arrowhead(right - 9 + light, top + 5 + light, kRight, 4, tint);
        else if (!(item->flags & FL_MENU_VALUE)) for (const CaptionGlyph& glyph : kCaptionGlyphs) if (item->argument() == glyph.command) draw_caption_glyph(glyph, left + light, top + (menu_row_h - 13) / 2 + light, tint);
    }
    const Fl_Font font = menu_font(item);
    draw_text(menu_name(item).c_str(), left + menu_gutter, top, right - left - menu_gutter, menu_row_h, FL_ALIGN_LEFT, ink, !etched, font);
    draw_text(menu_accel(item), right - menu_gutter - accel_w, top, accel_w + 1, menu_row_h, FL_ALIGN_LEFT, ink, !etched, font);
    if (!(item->flags & FL_MENU_DIVIDER)) return;
    fl_rectf(left + 1, top + menu_row_h + 4, right - left - 2, 1, sys_shadow);
    fl_rectf(left + 1, top + menu_row_h + 5, right - left - 2, 1, sys_hilight);
}

void ZineMenu::draw() {
    const Mnemonics marks;
    draw_edge_box<edge_window>(0, 0, w(), h(), sys_menu);
    fl_push_clip(menu_frame, list_y(), w() - 2 * menu_frame, list_h());
    for (int row = 0; row < count(); row++) draw_row(rows[(size_t)row], row == marked);
    fl_pop_clip();
    if (!tall()) return;
    const int middle = w() / 2 - 3;
    draw_arrowhead(middle, menu_frame + 3, kUp, 4, scrolled ? sys_menu_text : sys_gray_text);
    draw_arrowhead(middle, h() - menu_frame - menu_scroll_h + 4, kDown, 4, scrolled < whole - list_h() ? sys_menu_text : sys_gray_text);
}

/* An open menu, from the menu bar or at a point. */
class MenuRun : public Popups {
public:
    explicit MenuRun(ZineMenuBar* of = nullptr) : bar(of) {}
    ~MenuRun() override;
    /* They return the id of the chosen entry, or 0. */
    int from_bar(int title, bool by_key);
    int from_point(Fl_Window* window, int x, int y, const Fl_Menu_Item* items, int alignment);

protected:
    bool point(int event, int window, int x, int y) override;
    void type() override;

private:
    ZineMenuBar* const bar;
    const Fl_Menu_Item* picked = nullptr;
    bool closing = false; /* the open title was pressed again */
    int waiting = -1; /* the menu that settles soon */
    int scrolling = 0;

    ZineMenu& menu(int level) const { return *(ZineMenu*)windows[(size_t)level].get(); }
    int deepest() const { return (int)windows.size() - 1; }
    void open_title(int title, bool by_key);
    void step_title(int by);
    void point_at(int level, int row, bool now);
    void settle(int level);
    void leave_submenu();
    void choose(int level);
    int screen_h() const {
        int x, y, width, height;
        Fl::screen_xywh(x, y, width, height, owner->screen_num());
        return height;
    }
    static void settle_cb(void* self) {
        MenuRun* const run = (MenuRun*)self;
        if (run->running && run->waiting >= 0 && run->waiting <= run->deepest()) run->settle(run->waiting);
    }
    static void scroll_cb(void* self) {
        MenuRun* const run = (MenuRun*)self;
        if (!run->running || !run->scrolling || run->deepest() < 0) return;
        run->menu(run->deepest()).scroll(run->scrolling * menu_row_h);
        Fl::repeat_timeout(0.06, scroll_cb, self);
    }
};
MenuRun::~MenuRun() {
    Fl::remove_timeout(settle_cb, this);
    Fl::remove_timeout(scroll_cb, this);
}

int MenuRun::from_bar(int title, bool by_key) {
    begin(bar->window());
    open_title(title, by_key);
    wait();
    bar->sink(-1);
    return picked ? (int)picked->argument() : 0;
}

int MenuRun::from_point(Fl_Window* window, int x, int y, const Fl_Menu_Item* items, int alignment) {
    begin(window);
    windows.emplace_back(new ZineMenu(items, screen_h()));
    const int width = menu(0).w(), height = menu(0).h();
    menu(0).open(window, alignment & 8 ? x - width : alignment & 4 ? x - width / 2 : x,
                 alignment & 0x20 ? y - height : alignment & 0x10 ? y - height / 2 : y, x - width, y - height);
    wait();
    return picked ? (int)picked->argument() : 0;
}

void MenuRun::open_title(int title, bool by_key) {
    keep(0);
    waiting = -1;
    bar->sink(title);
    int left, width;
    const Fl_Menu_Item* const item = bar->title(title, left, width);
    if (!item->submenu() || !item->active() || !item[1].text) return;
    windows.emplace_back(new ZineMenu(item + 1, screen_h()));
    if (by_key) menu(0).mark(0);
    menu(0).open(owner, left, bar->y() + bar->h(), left, bar->y() - menu(0).h());
}

/* To the next title, or the one before, that is not disabled. */
void MenuRun::step_title(int by) {
    int count = 0, left, width;
    while (bar->title(count, left, width)) count++;
    int title = bar->sunken();
    do title = (title + by + count) % count;
    while (title != bar->sunken() && !bar->title(title, left, width)->active());
    open_title(title, true);
}

/* Closes what is open from another entry of the menu, and opens the submenu of the marked. */
void MenuRun::settle(int level) {
    waiting = -1;
    ZineMenu& from = menu(level);
    if (from.opened == from.marked) return;
    keep((size_t)level + 1);
    const Fl_Menu_Item* const item = from.item(from.marked);
    from.opened = item && item->submenu() && item->active() && item[1].text ? from.marked : -1;
    if (from.opened < 0) return;
    ZineMenu* const to = new ZineMenu(item + 1, screen_h());
    windows.emplace_back(to);
    const int top = from.top_of(from.marked) - menu_frame;
    to->open(&from, from.w() - menu_frame, top, menu_frame - to->w(), top);
}

void MenuRun::leave_submenu() {
    keep(windows.size() - 1);
    menu(deepest()).opened = waiting = -1;
}

/* The way into an open submenu can cross other entries, so they wait. */
void MenuRun::point_at(int level, int row, bool now) {
    for (int above = 0; above < level; above++) menu(above).mark(menu(above).opened);
    if (waiting >= 0 && waiting < level) waiting = -1;
    ZineMenu& under = menu(level);
    const int before = under.marked;
    under.mark(row);
    if (now) return settle(level);
    if (row == before) return;
    Fl::remove_timeout(settle_cb, this);
    waiting = row == under.opened ? -1 : level;
    if (waiting >= 0) Fl::add_timeout(0.4, settle_cb, this);
}

void MenuRun::choose(int level) {
    const Fl_Menu_Item* const item = menu(level).item(menu(level).marked);
    if (!item || !item->active()) return;
    if (item->submenu()) return settle(level);
    picked = item;
    close();
}

bool MenuRun::point(int event, int window, int x, int y) {
    const int edge = window >= 0 && window == deepest() ? menu(window).edge_at(y) : 0;
    if (edge && !scrolling) Fl::add_timeout(0.06, scroll_cb, this);
    if (edge != scrolling && !edge) Fl::remove_timeout(scroll_cb, this);
    scrolling = edge;
    if (window >= 0) {
        if (event == FL_MOUSEWHEEL) menu(window).scroll(Fl::event_dy() * menu_row_h);
        point_at(window, menu(window).row_at(x, y), event == FL_PUSH);
        if (event == FL_RELEASE && chooses()) choose(window);
        return true;
    }
    const int title = bar && window == kOwner && y >= bar->y() && y < bar->y() + bar->h() ? bar->title_at(x) : -1;
    if (title >= 0) {
        if (event == FL_PUSH) closing = title == bar->sunken();
        if (title != bar->sunken()) {
            closing = false;
            open_title(title, false);
        }
        if (event != FL_RELEASE) return true;
        int left, width;
        const Fl_Menu_Item* const item = bar->title(title, left, width);
        if (!item->submenu() && item->active()) picked = item;
        if (closing || picked) close();
        return true;
    }
    if (event == FL_PUSH) return false;
    if (event == FL_RELEASE && chooses()) close();
    else if (deepest() >= 0) point_at(deepest(), -1, false);
    return true;
}

void MenuRun::type() {
    const int key = Fl::event_key(), level = deepest();
    if (key == FL_Alt_L || key == FL_Alt_R || key == FL_F + 10) return close();
    if (key == FL_Escape) return level > 0 ? leave_submenu() : close();
    if (key == FL_Left && level > 0) return leave_submenu();
    if (level < 0) {
        if (key == FL_Left || key == FL_Right) return step_title(key == FL_Left ? -1 : 1);
        if (key != FL_Enter && key != FL_KP_Enter) return;
        int left, width;
        const Fl_Menu_Item* const item = bar->title(bar->sunken(), left, width);
        if (item->active() && !item->submenu()) picked = item;
        return close();
    }
    ZineMenu& on = menu(level);
    const int last = on.count() - 1;
    int row = -1;
    bool choice = false;
    switch (key) {
        case FL_Home: row = 0; break;
        case FL_End: row = last; break;
        case FL_Down: row = on.marked < last ? on.marked + 1 : 0; break;
        case FL_Up: row = on.marked > 0 ? on.marked - 1 : last; break;
        case FL_Left: if (bar) step_title(-1); return;
        case FL_Right: {
            const Fl_Menu_Item* const item = on.item(on.marked);
            if (!item || !item->submenu() || !item->active()) {
                if (bar) step_title(1);
                return;
            }
            row = on.marked;
            choice = true;
            break;
        }
        case FL_Enter:
        case FL_KP_Enter: row = on.marked; choice = true; break;
        default: {
            /* The next with the letter; with a second one Enter chooses. */
            const unsigned typed = first_letter(Fl::event_text());
            int hits = 0;
            for (int i = last + 1; typed && i > 0; i--) {
                const int at = (on.marked + i) % (last + 1);
                if (menu_letter(on.item(at)) != typed) continue;
                row = at;
                hits++;
            }
            choice = hits == 1;
        }
    }
    if (row < 0) return;
    on.mark(row);
    on.reveal(row);
    if (!choice) return;
    choose(level);
    if (running && deepest() > level) menu(level + 1).mark(0);
}

/* ───────────────────────────────────────── the menu bar */

ZineMenuBar::~ZineMenuBar() {
    delete over;
    delete child_icon;
    free_menu(shown);
    free_menu(next);
}

const Fl_Menu_Item* ZineMenuBar::title(int index, int& left, int& width) const {
    left = x() + (holds ? 20 : 2);
    width = 0;
    if (!shown) return nullptr;
    for (const Fl_Menu_Item* item = shown; item->text; item = item->next()) {
        left += width;
        width = menu_text_w(item->text) + 12;
        if (!index--) return item;
    }
    return nullptr;
}
int ZineMenuBar::title_at(int at) const {
    int left, width;
    for (int title = 0; this->title(title, left, width); title++) if (at >= left && at < left + width) return title;
    return -1;
}
/* Of Alt and a letter, -1 for none. */
int ZineMenuBar::title_of_key() const {
    if (!Fl::event_alt()) return -1;
    const unsigned typed = first_letter(Fl::event_text()), key = (unsigned)Fl::event_key();
    int left, width;
    for (int title = 0; const Fl_Menu_Item* const item = this->title(title, left, width); title++) {
        const unsigned letter = (unsigned)fl_tolower(Fl_Widget::label_shortcut(item->text));
        if (letter && item->active() && (letter == typed || letter == key)) return title;
    }
    return -1;
}

void ZineMenuBar::draw() {
    const Mnemonics marks;
    fl_rectf(x(), y(), w(), h(), sys_menu);
    int left, width;
    for (int title = 0; const Fl_Menu_Item* const item = this->title(title, left, width); title++) {
        const bool enabled = item->active() != 0, down = enabled && title == open;
        if (down) edge_sunken(left, y() + 1, width, h() - 1);
        else if (enabled && title == raised) edge_raised(left, y() + 1, width, h() - 1);
        draw_text(item->text, left + down, y() + 1 + down, width, h() - 2, FL_ALIGN_CENTER, sys_menu_text, enabled);
    }
    if (over) over->draw(x(), y());
    if (!holds) return;
    if (child_icon) child_icon->draw(x() + 2, y() + (h() - 16) / 2);
    for (int i = 0; i < 3; i++) draw_caption_button(kCaptionGlyphs[i], button_x(i), button_y(), sunk && pressed == i, works(i));
}

void ZineMenuBar::hold(bool is_shown, Fl_RGB_Image* icon, bool can_close, bool can_minimize) {
    delete child_icon;
    child_icon = icon;
    holds = is_shown;
    closes = can_close;
    minimizes = can_minimize;
    redraw();
}

/* The button at a place, 3 for the icon and -1 for none. */
int ZineMenuBar::button_at(int left, int top) const {
    if (!holds) return -1;
    if (left < x() + 20) return 3;
    for (int i = 0; i < 3; i++) if (left >= button_x(i) && left < button_x(i) + 16 && top >= button_y() && top < button_y() + 14) return i;
    return -1;
}

void fltk_set_menu_buttons(int shown, const unsigned char* rgba, int len, int can_close, int can_minimize) {
    if (!g_menubar) return;
    Fl_RGB_Image* icon = nullptr;
    if (shown && len == 16 * 16 * 4) {
        unsigned char* const pixels = new unsigned char[16 * 16 * 4];
        memcpy(pixels, rgba, 16 * 16 * 4);
        icon = new Fl_RGB_Image(pixels, 16, 16, 4);
        icon->alloc_array = 1;
    }
    g_menubar->hold(shown != 0, icon, can_close != 0, can_minimize != 0);
}

void fltk_set_menu_picture(int w, int h, const unsigned char* bgra, int len) {
    if (!g_menubar || w <= 0 || h <= 0 || w > 8192 || h > 256 || len < w * h * 4) return;
    unsigned char* const rgba = new unsigned char[(size_t)w * (size_t)h * 4];
    for (int i = 0; i < w * h * 4; i += 4) {
        rgba[i] = bgra[i + 2];
        rgba[i + 1] = bgra[i + 1];
        rgba[i + 2] = bgra[i];
        rgba[i + 3] = bgra[i + 3];
    }
    Fl_RGB_Image* const image = new Fl_RGB_Image(rgba, w, h, 4);
    image->alloc_array = 1;
    g_menubar->cover(image);
}

int ZineMenuBar::handle(int event) {
    if (event == FL_ENTER || event == FL_MOVE || event == FL_LEAVE) {
        rise(event == FL_LEAVE ? -1 : title_at(Fl::event_x()));
        return 1;
    }
    if (pressed >= 0 && (event == FL_DRAG || event == FL_RELEASE)) {
        const int button = pressed;
        const bool on = button_at(Fl::event_x(), Fl::event_y()) == button;
        sunk = on && event == FL_DRAG;
        redraw();
        if (event == FL_DRAG) return 1;
        pressed = -1;
        if (on) emit(FLTK_EVT_MENU_BUTTON, kCaptionGlyphs[button].command, 0);
        return 1;
    }
    if (event != FL_PUSH && event != FL_SHORTCUT) return Fl_Widget::handle(event);
    rise(-1);
    if (event == FL_PUSH) {
        const int button = button_at(Fl::event_x(), Fl::event_y());
        if (button == 3) emit(FLTK_EVT_MENU_BUTTON, Fl::event_clicks() ? 0xF060 : 0xF090, 0); /* SC_CLOSE, SC_MOUSEMENU */
        if (button == 3 || (button >= 0 && !works(button))) return 1;
        if (button >= 0) {
            pressed = button;
            sunk = true;
            redraw();
            return 1;
        }
    }
    const int chosen = event == FL_PUSH ? title_at(Fl::event_x()) : title_of_key();
    if (chosen < 0) return event == FL_PUSH;
    /* The guest may change the menu before it shows, or delete its window. */
    Fl_Widget_Tracker self(this);
    emit(FLTK_EVT_MENU_OPEN, 0, 0);
    if (self.deleted()) return 1;
    int left, width, id;
    const Fl_Menu_Item* const item = title(chosen, left, width);
    if (!item || !item->active()) return 1;
    {
        const OpenMenu open_here(this);
        id = MenuRun(this).from_bar(chosen, event == FL_SHORTCUT);
    }
    if (self.deleted()) return 1;
    Fl_Menu_Item* const waiting = next;
    next = nullptr;
    if (waiting) set(waiting);
    if (id) emit(FLTK_EVT_MENU_CMD, id, 0);
    return 1;
}

/* A menu bar without entries, which takes no room yet. */
static ZineMenuBar* new_menu_bar(Fl_Window* window) {
    ZineMenuBar* const bar = new ZineMenuBar(window->w());
    bar->hide();
    window->add(bar);
    return bar;
}

/* ─────────────────────────────────── public C API impl */

extern "C" {

void fltk_init(int w, int h, const char* title, const fltk_callbacks* callbacks) {
    Fl::event_dispatch(guest_dispatch);
    g_cb = *callbacks;
    Fl::lock();   /* enable FLTK multithreading */

    set_look();

    /* What every window shows until the guest brings an icon of its own. */
    const Fl_RGB_Image* icons[] = {new_picture(kMark16, 16), new_picture(kMark32, 32)};
    Fl_Window::default_icons(icons, 2);

    g_window = new ZineWindow(w, h, title);
    g_window->color(sys_face);
    /* FLTK runs the callback for the close box, and for an Escape no control
       took. The guest decides what closing does. */
    g_window->callback([](Fl_Widget*, void*) {
        if (Fl::callback_reason() != FL_REASON_CANCELLED) emit(FLTK_EVT_CLOSE, 0, 0);
    });

    g_menubar = new_menu_bar(g_window);

    g_canvas = new ZineCanvas(w, h);
    /* What shows until the guest paints: the button face, as on the web. */
    g_canvas->color(sys_face);
    g_canvas->box(FL_FLAT_BOX);
    g_canvas->tooltip("Application display");

    g_window->end();
    g_window->resizable(g_canvas);
    Fl::screen_count(); /* opens the display on this thread */
    Fl_Screen_Driver::secret_input_character = '*';
}

void fltk_set_caret(int x, int y, int w, int h) {
    if (g_canvas) ((ZineCanvas*)g_canvas)->set_caret(x, y, w, h);
}

void fltk_show_window(int visible) {
    if (!g_window) return;
    if (visible) g_window->show();
    else g_window->hide();
}

static void report_edit_selection(bool to_guest);
static void report_clipboard(int source, void*);
void fltk_wait(double seconds) {
    static bool watches_clipboard = false;
    if (!watches_clipboard && Fl::first_window()) { /* asking takes a window */
        watches_clipboard = true;
        Fl::add_clipboard_notify(report_clipboard);
        report_clipboard(1, nullptr);
    }
    Fl::wait(seconds);
    report_edit_selection(true);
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
    /* FLTK exposes the tooltip as the canvas AT name, so it names the guest
       window the canvas holds (WCAG 4.1.2), as the web twin's set_title does.
       An empty title keeps the creation name. */
    if (g_canvas && title && title[0]) {
        char tip[576];
        snprintf(tip, sizeof(tip), "Zine guest application screen: %s", title);
        g_canvas->copy_tooltip(tip);
    }
}

/* Reports the size the window has once the program's own changes are done, when a
   window manager gave it another. */
static void settle_size(void*) {
    g_sizing = false;
    if (g_window->w() != g_asked_w || g_window->h() != g_asked_h) emit(FLTK_EVT_RESIZE, g_window->w() - g_beside, g_window->h() - bar_h() - g_below);
}

/* The program knows the sizes it asks for. The X server repeats each, late ones too
   when the program has asked for another since. */
static void size_window(int w, int h) {
    g_sizing = true;
    g_asked_w = w;
    g_asked_h = h;
    Fl::remove_timeout(settle_size);
    Fl::add_timeout(0.5, settle_size);
    g_window->size(w, h);
}

void fltk_resize_window(int w, int h) {
    if (g_window) size_window(w + g_beside, h + bar_h() + g_below);
}

void fltk_set_window_margins(int beside, int below) {
    if (!g_window || (beside == g_beside && below == g_below)) return;
    const int w = g_window->w() - g_beside + beside, h = g_window->h() - g_below + below;
    g_beside = beside;
    g_below = below;
    size_window(w, h);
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
       g_imgbuf by reference (alloc_array==0), so at the same size the swapped
       pixels above are already the image's array. uncache() drops the cached
       platform pixmap so the next draw re-reads g_imgbuf. On a size change,
       install the new image on the canvas before deleting the old one (deleted
       below, after redraw): the old image references g_imgbuf, which the
       realloc above may have freed, and the canvas must never hold a deleted
       image. */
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

/* Menu under construction, as an array of FLTK: a submenu title is followed by its
   entries and an entry without a label. */
static Fl_Menu_Item* g_menu_build = nullptr;
static int g_menu_build_count = 0;
static int g_menu_build_cap = 0;

static void menu_push(const char* label, int id, int flags) {
    Fl_Menu_Item* item = grow(g_menu_build, g_menu_build_count, g_menu_build_cap);
    if (!item) return;
    int own = 0;
    if (flags & FLTK_MENU_DISABLED) own |= FL_MENU_INACTIVE;
    if (flags & FLTK_MENU_CHECKED) own |= FL_MENU_VALUE;
    if (flags & FLTK_MENU_RADIO) own |= FL_MENU_RADIO;
    if (flags & FLTK_MENU_DIVIDER) own |= FL_MENU_DIVIDER;
    *item = {label ? strdup(label) : nullptr, 0, nullptr, (void*)(intptr_t)id, own, 0, 0, 0, 0};
    if (flags & FLTK_MENU_DEFAULT) item->labelfont_ = FL_BOLD;
}

/* Ends the menu under construction and hands it to the caller, who releases it
   with free_menu. Null when out of memory. */
static Fl_Menu_Item* take_menu(void) {
    menu_push(nullptr, 0, 0);
    Fl_Menu_Item* items = g_menu_build;
    if (items) items[g_menu_build_count - 1].text = nullptr;
    g_menu_build = nullptr;
    g_menu_build_count = g_menu_build_cap = 0;
    return items;
}

void fltk_menu_item(const char* label, int id, int flags) { menu_push(label, id, flags); }

void fltk_menu_submenu(const char* label, int flags) {
    const int at = g_menu_build_count;
    menu_push(label, 0, flags);
    if (g_menu_build_count > at) g_menu_build[at].flags |= FL_SUBMENU;
}

void fltk_menu_end_submenu(void) { menu_push(nullptr, 0, 0); }

/* A bar that appears or goes moves the controls and grows or shrinks its window:
   the client area keeps its size. */
void ZineMenuBar::set(Fl_Menu_Item* items) {
    if (has_open_menu(this)) {
        free_menu(next);
        next = items;
        return;
    }
    redraw();
    free_menu(shown);
    cover(nullptr);
    shown = items;
    const bool full = items->text != nullptr;
    if (full == (visible() != 0)) return;
    if (full) show();
    else hide();
    const int moved = full ? menubar_h : -menubar_h;
    for (int i = 0; i < parent()->children(); i++) {
        Fl_Widget* w = parent()->child(i);
        if (w != this && w != g_canvas) w->position(w->x(), w->y() + moved);
    }
    if (parent() == g_window) size_window(g_window->w(), g_window->h() + moved);
    else parent()->size(parent()->w(), parent()->h() + moved);
}

static ZineMenuBar* dialog_bar(void);

void fltk_menu_show_bar(int in_dialog) {
    Fl_Menu_Item* items = take_menu();
    ZineMenuBar* const bar = in_dialog ? dialog_bar() : g_menubar;
    if (!bar || !items) return free_menu(items);
    bar->set(items);
}

/* Opens the menu under construction at (x, y) in `window`; the id of the chosen entry, or 0. */
static int popup_menu(Fl_Window* window, int x, int y, int alignment = 0) {
    Fl_Menu_Item* items = take_menu();
    int id = 0;
    if (items && items->text) {
        const OpenMenu open(window);
        id = MenuRun().from_point(window, x, y, items, alignment);
    }
    free_menu(items);
    return id;
}

/* The entry of the menu bar with `id`, or null. Ids above 0x10000 are its submenus by
   number, which have none. */
static Fl_Menu_Item* find_menu_item(int id) {
    int submenus = 0x10000;
    Fl_Menu_Item* const items = g_menubar ? g_menubar->shown : nullptr;
    for (int i = 0; items && i < items->size(); i++) {
        if (items[i].text && (items[i].submenu() ? ++submenus : items[i].argument()) == id) return &items[i];
    }
    return nullptr;
}

void fltk_enable_menu_item(int id, int enabled) {
    Fl_Menu_Item* const item = find_menu_item(id);
    if (!item) return;
    if (enabled) item->activate();
    else item->deactivate();
    g_menubar->redraw();
}

void fltk_check_menu_item(int id, int checked, int radio) {
    Fl_Menu_Item* const item = find_menu_item(id);
    if (item && !item->submenu()) item->flags = (item->flags & ~(FL_MENU_VALUE | FL_MENU_RADIO)) | (checked ? FL_MENU_VALUE : 0) | (radio ? FL_MENU_RADIO : 0);
}

void fltk_lock(void) {
    Fl::lock();
}

void fltk_unlock(void) {
    Fl::unlock();
}

}  /* extern "C" */

/* ───────────────────────────────────────── controls */

/* Drops the '&' that marks the next letter. */
static std::string without_mnemonics(const char* text) {
    std::string out;
    for (; *text; text++) {
        if (*text == '&' && !*++text) break;
        out += *text;
    }
    return out;
}

/* ───────────────────────────────────────── widgets */

/* Alt and the mnemonic of a caption go to the control after it that takes the focus. */
static int focus_after(const Fl_Widget* caption) {
    if (!caption->shortcut_label() || !caption->label() || !Fl_Widget::test_shortcut(caption->label(), true)) return 0;
    const Fl_Group* parent = caption->parent();
    for (int i = parent->find(caption) + 1; i < parent->children(); i++) {
        if (parent->child(i)->take_focus()) return 1;
    }
    return 0;
}

/* A dotted focus rectangle: every other pixel of the outline. */
static void draw_focus_dots(int x, int y, int w, int h, Fl_Color c = sys_text) {
    fl_color(c);
    for (int i = 0; i < w; i++) {
        if (i % 2 == 0) fl_rectf(x + i, y, 1, 1);
        if ((i + h - 1) % 2 == 0) fl_rectf(x + i, y + h - 1, 1, 1);
    }
    for (int i = 1; i < h - 1; i++) {
        if (i % 2 == 0) fl_rectf(x, y + i, 1, 1);
        if ((i + w - 1) % 2 == 0) fl_rectf(x + w - 1, y + i, 1, 1);
    }
}

/* A small button with an arrowhead of `rows` rows. Pressed, it is flat in a gray
   line and the arrowhead moves by a pixel. */
static void draw_arrow_button(int x, int y, int w, int h, Direction to, int rows, bool pressed, bool enabled = true) {
    fl_rectf(x, y, w, h, sys_face);
    if (pressed) draw_frame(x, y, w, h, sys_shadow, sys_shadow);
    else edge_window(x, y, w, h);
    const bool upright = to == kUp || to == kDown;
    const int across = 2 * rows - 1;
    x += (w - (upright ? across : rows)) / 2 + pressed;
    y += (h - (upright ? rows : across)) / 2 + pressed;
    if (!enabled) draw_arrowhead(x + 1, y + 1, to, rows, sys_hilight);
    draw_arrowhead(x, y, to, rows, enabled ? sys_text : sys_gray_text);
}

static void era_scrollbar(Fl_Scrollbar& bar) {
    bar.box(kTrackBox);
    bar.slider(kThumbBox);
}

/* FLTK draws a thumb and no arrows in a bar shorter than three of them. Here the arrows
   have half of it each. `g_held_bar` is the one with the button down, `g_holder` its parent. */
static bool is_short(const Fl_Scrollbar& bar) {
    return bar.type() == FL_HORIZONTAL ? bar.w() < 3 * bar.h() : bar.h() < 3 * bar.w();
}
static Fl_Scrollbar* g_held_bar = nullptr;
static const Fl_Widget* g_holder = nullptr;
static void step_held(void) {
    const bool flat = g_held_bar->type() == FL_HORIZONTAL;
    const bool onward = flat ? g_press_x >= g_held_bar->x() + g_held_bar->w() / 2 : g_press_y >= g_held_bar->y() + g_held_bar->h() / 2;
    const int to = (int)g_held_bar->clamp(g_held_bar->value() + (onward ? 1 : -1) * g_held_bar->linesize());
    if (to != g_held_bar->value()) {
        g_held_bar->Fl_Slider::value(to);
        g_held_bar->do_callback();
    }
}
static void repeat_step(void*) {
    if (!g_holder || Fl::pushed() != g_holder) return;
    step_held();
    Fl::repeat_timeout(0.05, repeat_step);
}
/* For the start of handle() of its parent. Whether the event was for a short bar. */
static bool hold_short_bar(Fl_Widget* parent, Fl_Scrollbar& bar, int event) {
    if (event == FL_PUSH && bar.visible_r() && is_short(bar) && Fl::event_inside(&bar)) {
        g_held_bar = &bar;
        g_holder = parent;
        note_press();
        Fl::pushed(parent);
        Fl::add_timeout(0.3, repeat_step);
        step_held();
        parent->redraw();
        return true;
    }
    if (g_holder != parent || g_held_bar != &bar || (event != FL_DRAG && event != FL_RELEASE)) return false;
    if (event == FL_RELEASE) {
        Fl::remove_timeout(repeat_step);
        g_holder = nullptr;
        parent->redraw();
    }
    return true;
}

/* Draws the arrows of a scroll bar over FLTK's. */
static void draw_scroll_arrows(const Fl_Scrollbar& bar) {
    if (!bar.visible()) return;
    const bool flat = bar.type() == FL_HORIZONTAL, held = is_short(bar) ? g_holder && g_held_bar == &bar : Fl::pushed() == &bar;
    const int length = flat ? bar.w() : bar.h(), deep = flat ? bar.h() : bar.w(), size = is_short(bar) ? length / 2 : deep;
    if (is_short(bar)) draw_track(bar.x(), bar.y(), bar.w(), bar.h(), sys_face);
    for (int end = 0; end < 2; end++) {
        const int at = end ? length - size : 0;
        const int x = bar.x() + (flat ? at : 0), y = bar.y() + (flat ? 0 : at), w = flat ? size : deep, h = flat ? deep : size;
        const bool pressed = held && g_press_x >= x && g_press_x < x + w && g_press_y >= y && g_press_y < y + h;
        draw_arrow_button(x, y, w, h, (Direction)((flat ? kLeft : kUp) + end), 4, pressed);
    }
}

/* A scroll bar with nothing to scroll: grey arrows and no thumb. */
static void draw_idle_bar(const Fl_Scrollbar& bar) {
    const bool flat = bar.type() == FL_HORIZONTAL;
    const int length = flat ? bar.w() : bar.h(), size = std::min(flat ? bar.h() : bar.w(), length / 2);
    draw_track(bar.x(), bar.y(), bar.w(), bar.h(), sys_face);
    for (int end = 0; end < 2; end++) {
        const int at = end ? length - size : 0;
        draw_arrow_button(bar.x() + (flat ? at : 0), bar.y() + (flat ? 0 : at), flat ? size : bar.w(), flat ? bar.h() : size,
                          (Direction)((flat ? kLeft : kUp) + end), 4, false, false);
    }
}

/* What the program drew for an owner-drawn control. The text is centered in the box
   the program gave it: the program measured it by an average width. */
struct Picture {
    struct Run { int x, y, w, h; Fl_Color color; std::string text; };
    std::unique_ptr<Fl_RGB_Image> image;
    std::vector<Run> runs;

    void draw(int x, int y, int w, int h) const;
};
void Picture::draw(int x, int y, int w, int h) const {
    fl_push_clip(x, y, w, h);
    image->draw(x, y);
    for (const Run& run : runs) draw_text(run.text.c_str(), x + run.x - run.w, y + run.y, run.w * 3, run.h, FL_ALIGN_CENTER, run.color);
    fl_pop_clip();
}

/* Splits the arguments of fltk_set_control_pictures. */
static std::vector<Picture> new_pictures(int w, int h, const unsigned char* rgb, int len, const char* text) {
    const int size = w * h * 3;
    std::vector<Picture> pictures(size > 0 ? (size_t)(len / size) : 0);
    for (size_t i = 0; i < pictures.size(); i++) {
        unsigned char* const pixels = new unsigned char[(size_t)size];
        memcpy(pixels, rgb + i * (size_t)size, (size_t)size);
        pictures[i].image.reset(new Fl_RGB_Image(pixels, w, h, 3));
        pictures[i].image->alloc_array = 1;
    }
    for (const char* line = text; *line;) {
        const char* const end = strchrnul(line, '\n');
        unsigned look, color;
        Picture::Run run;
        int start = 0;
        if (sscanf(line, "%u %d %d %d %d %u %n", &look, &run.x, &run.y, &run.w, &run.h, &color, &start) == 6 && look < pictures.size()) {
            run.color = fl_rgb_color((uchar)color, (uchar)(color >> 8), (uchar)(color >> 16)); /* 0x00BBGGRR */
            if (line + start < end) run.text.assign(line + start, end);
            pictures[look].runs.push_back(run);
        }
        line = *end ? end + 1 : end;
    }
    return pictures;
}

/* The sunken edge of an extended window style, or `flat` for none. */
static Fl_Boxtype edge_of(unsigned exstyle, Fl_Boxtype flat) {
    return exstyle & 0x200 ? FL_DOWN_BOX : exstyle & 0x20000 ? FL_THIN_DOWN_BOX : flat; /* WS_EX_CLIENTEDGE, WS_EX_STATICEDGE */
}

/* A push button. The default one, or the one with the focus, has a black frame. */
class ZineButton : public Fl_Button {
public:
    bool is_default = false;
    Fl_Boxtype edge = FL_NO_BOX;   /* around the pictures */
    /* The whole button at rest, pressed and with the focus, or what stands on it in
       place of its label and the same disabled, each with a free column and row. */
    std::vector<Picture> pictures;

    ZineButton(int x, int y, int w, int h, const char* label) : Fl_Button(x, y, w, h, label) { era_text(this); }
    ~ZineButton() override;
    int handle(int event) override;

protected:
    void draw() override;
};
ZineButton::~ZineButton() = default;

int ZineButton::handle(int event) {
    const int taken = Fl_Button::handle(event);
    if ((event != FL_FOCUS && event != FL_UNFOCUS) || !parent()) return taken;
    /* The frame moves between the default button and the one with the focus. */
    for (int i = 0; i < parent()->children(); i++) {
        ZineButton* other = as<ZineButton>(parent()->child(i));
        if (other && other->is_default) other->redraw();
    }
    return taken;
}

void ZineButton::draw() {
    const bool pressed = value() != 0, focused = Fl::focus() == this;
    if (pictures.size() == 3) {
        const int d = Fl::box_dx(edge);
        draw_box(edge, x(), y(), w(), h(), color());
        return pictures[pressed ? 1 : focused ? 2 : 0].draw(x() + d, y() + d, w() - 2 * d, h() - 2 * d);
    }
    const ZineButton* other = as<ZineButton>(Fl::focus());
    const int line = pressed || focused || (is_default && active_r() && !(other && other->window() == window()));
    fl_rectf(x(), y(), w(), h(), color());
    if (line) draw_frame(x(), y(), w(), h(), sys_frame, sys_frame);
    if (pressed) draw_frame(x() + 1, y() + 1, w() - 2, h() - 2, sys_shadow, sys_shadow);
    else edge_button(x() + line, y() + line, w() - 2 * line, h() - 2 * line);
    if (pictures.size() == 2) {
        const Picture& look = pictures[active_r() ? 0 : 1];
        const int wide = look.image->w(), high = look.image->h();
        fl_push_clip(x() + 2, y() + 2, w() - 4, h() - 4);
        look.draw(x() + (w() - wide + 1) / 2 + pressed, y() + (h() - high + 1) / 2 + pressed, wide, high);
        fl_pop_clip();
    } else {
        draw_label(x() + 2 + pressed, y() + 1 + pressed, w() - 4, h() - 4); /* a mnemonic clears the dots below */
    }
    if (focused) draw_focus_dots(x() + 4, y() + 4, w() - 8, h() - 8);
}

/* A check box or a radio button. */
class ZineCheck : public Fl_Light_Button {
public:
    ZineCheck(int x, int y, int w, int h, const char* label, bool is_round)
        : Fl_Light_Button(x, y, w, h, label), round(is_round) {
        era_text(this);
        box(FL_FLAT_BOX);
        align(FL_ALIGN_LEFT | FL_ALIGN_INSIDE | FL_ALIGN_CLIP);
    }
    ~ZineCheck() override;
    int handle(int event) override;

protected:
    void draw() override;

private:
    bool round;
    char before = 0; /* the value until the button is released */
};
ZineCheck::~ZineCheck() = default;

int ZineCheck::handle(int event) {
    if (event == FL_PUSH) before = value();
    return Fl_Light_Button::handle(event);
}

/* The 12x12 well of a radio button, in inks. A space is the
   inside, whose color changes; a dot shows the widget. */
static const char kRadioWell[] =
    "....GGGG...."
    "..GGDDDDGG.."
    ".GDD    DDW."
    ".GD      FW."
    "GD        FW"
    "GD        FW"
    "GD        FW"
    "GD        FW"
    ".GD      FW."
    ".GFF    FFW."
    "..WWFFFFWW.."
    "....WWWW....";

void ZineCheck::draw() {
    const LabelInk ink_of_label(this);
    int text_w = 0, text_h = 0;
    if (label()) {
        fl_font(labelfont(), labelsize());
        fl_measure(without_mnemonics(label()).c_str(), text_w, text_h, 0);
    }
    /* Only the rows it draws on: templates place it over the edge of what is above. */
    const int rows = std::min(h(), std::max(text_h + 3, (int)check_w));
    if (box() != FL_NO_BOX) fl_rectf(x(), y() + (h() - rows) / 2, w(), rows, color());
    const bool held = Fl::pushed() == this && Fl::event_inside(this);
    const Fl_Color well = held || !active_r() ? sys_face : sys_window, mark = active_r() ? sys_window_text : sys_gray_text;
    const int size = round ? radio_w : check_w, top = y() + (h() - check_w) / 2 + round; /* on the line of the text */
    const bool marked = (held ? before : value()) != 0;
    if (round) {
        for (int i = 0; i < size * size; i++) {
            const char c = kRadioWell[i];
            if (c != '.') fl_rectf(x() + i % size, top + i / size, 1, 1, c == ' ' ? well : (Fl_Color)(ink(c) & 0xFFFFFF00));
        }
        if (marked) {
            fl_rectf(x() + 5, top + 4, 2, 4, mark);
            fl_rectf(x() + 4, top + 5, 4, 2, mark);
        }
    } else {
        draw_edge_box<edge_well>(x(), top, size, size, well);
        if (marked) draw_check_mark(x() + 3, top + 3, mark);
    }
    if (!label() || !*label()) return;
    const int left = x() + check_text_x;
    draw_label(left, y(), x() + w() - left, h());
    if (Fl::focus() != this) return;
    /* Around the text and its mnemonic, inside the control */
    const int text_top = y() + (h() - text_h) / 2, ring_top = std::max(y(), text_top - 1);
    draw_focus_dots(left - 1, ring_top, std::min(text_w + 2, x() + w() - left + 1), std::min(y() + h(), text_top + text_h + 2) - ring_top);
}

/* A box of text. FLTK's own insets a label at the left or the right by 3px. */
class ZineText : public Fl_Box {
public:
    int inset; /* between the edge of the box and the text */
    std::vector<Picture> pictures; /* one at most */
    bool underline = false, strike_out = false;

    ZineText(Fl_Boxtype edge, int x, int y, int w, int h, const char* label, Fl_Align align, int inset_px = 0)
        : Fl_Box(edge, x, y, w, h, label), inset(inset_px) {
        era_text(this);
        this->align(align | FL_ALIGN_INSIDE | FL_ALIGN_CLIP);
    }
    ~ZineText() override;
    int handle(int event) override { return event == FL_SHORTCUT ? focus_after(this) : Fl_Box::handle(event); }

protected:
    void draw() override;
};
ZineText::~ZineText() = default;
void ZineText::draw() {
    const LabelInk ink_of_label(this);
    g_underline = underline;
    g_strike_out = strike_out;
    draw_box();
    const int dy = Fl::box_dy(box()), dx = dy + inset;
    if (pictures.empty())
        draw_label(x() + dx, y() + dy, w() - 2 * dx, h() - 2 * dy);
    else
        pictures[0].draw(x() + dy, y() + dy, w() - 2 * dy, h() - 2 * dy);
    g_underline = g_strike_out = false;
    redraw_above(this);
}

/* A SysLink: text with its links between <A> and </A>. It reports a click on one,
   or Enter or Space. */
class ZineLink : public Fl_Box {
public:
    ZineLink(int x, int y, int w, int h, const char* label) : Fl_Box(FL_NO_BOX, x, y, w, h, label) {
        era_text(this);
        set_visible_focus();
    }
    ~ZineLink() override;
    int handle(int event) override;

protected:
    void draw() override;

private:
    /* Walks the text, broken into lines between words, drawing it or not, and says
       whether the pointer is on a link. */
    bool walk(bool drawing) const;
};
ZineLink::~ZineLink() = default;

bool ZineLink::walk(bool drawing) const {
    bool in_link = false, hit = false;
    int left = x(), top = y();
    for (const char* at = label() ? label() : ""; *at;) {
        const char* end = at;
        while (*end && strncasecmp(end, "<a", 2) != 0 && strncasecmp(end, "</a>", 4) != 0) end++;
        fl_font(labelfont(), labelsize());
        for (const char* from = at; from < end;) {
            /* What fits of the run, up to a space unless the line is one long word. */
            const char* to = from;
            bool broken = false;
            while (to < end) {
                const char* word = to + strspn(to, " ");
                while (word < end && *word != ' ' && *word != '\n') word++;
                if (left + (int)fl_width(from, (int)(word - from)) > x() + w() && (to > from || left > x())) {
                    broken = true;
                    break;
                }
                to = word;
                if (to < end && *to == '\n') { broken = true; break; }
            }
            const std::string run(from, to);
            const int run_w = (int)(fl_width(run.c_str()) + 0.5);
            if (in_link && Fl::event_inside(left, top, run_w, line_h)) hit = true;
            if (drawing && run_w) {
                draw_text(run.c_str(), left, top, run_w + 1, line_h, FL_ALIGN_LEFT, in_link ? sys_hot : sys_text, active_r());
                if (in_link) fl_rectf(left, top + line_h - 2, run_w, 1, active_r() ? sys_hot : sys_gray_text);
                if (in_link && Fl::focus() == this) draw_focus_dots(left - 1, top, run_w + 2, line_h);
            }
            left += run_w;
            from = to;
            if (broken) {
                left = x();
                top += line_h;
                if (from < end && (*from == ' ' || *from == '\n')) from++;
            }
        }
        if (!*end) break;
        in_link = end[1] != '/';
        end += strcspn(end, ">");
        at = *end ? end + 1 : end;
    }
    return hit;
}

void ZineLink::draw() {
    fl_push_clip(x() - 1, y(), w() + 1, h());
    walk(true);
    fl_pop_clip();
}

int ZineLink::handle(int event) {
    switch (event) {
        case FL_ENTER: case FL_MOVE:
            window()->cursor(walk(false) ? FL_CURSOR_HAND : FL_CURSOR_DEFAULT);
            return 1;
        case FL_LEAVE:
            window()->cursor(FL_CURSOR_DEFAULT);
            return 1;
        case FL_PUSH:
            if (walk(false)) take_focus();
            return 1;
        case FL_RELEASE:
            if (walk(false)) do_callback();
            return 1;
        case FL_FOCUS: case FL_UNFOCUS:
            parent()->redraw();
            return 1;
        case FL_KEYBOARD:
            if (Fl::event_key() != FL_Enter && Fl::event_key() != ' ') return 0;
            do_callback();
            return 1;
        default:
            return Fl_Box::handle(event);
    }
}

/* The three ridges of a size grip that ends at `right` and `bottom`, each a white
   line above two gray ones. */
static void draw_grip(int right, int bottom) {
    for (int column = 0; column < 12; column++) {
        for (int row = 11 - column; row < 12; row++) {
            const int ridge = (column + row - 11) % 4;
            if (ridge < 3) fl_rectf(right - 11 + column, bottom - 11 + row, 1, 1, ridge ? sys_shadow : sys_hilight);
        }
    }
}

/* A scroll bar that is a control of its own, or the size grip of a dialog. */
static int ctrl_id_of(const Fl_Widget* w);
static Fl_Widget* find_ctrl(int id);
static bool counts_by_key(const Fl_Widget* field);

/* A scroll bar of the guest. It reports what the user does and stands where the guest puts
   it, but for the thumb while the user holds it. */
class ZineScrollBar : public Fl_Widget {
public:
    ZineScrollBar(int x, int y, int w, int h, bool vertical) : Fl_Widget(x, y, w, h), upright(vertical) {}
    ~ZineScrollBar() override;
    int handle(int event) override;
    void set(int min, int max, int page_size, int position, bool off);
    void set_style(unsigned style) {
        grip = (style & 0x18) != 0; /* SBS_SIZEBOX, SBS_SIZEGRIP */
        tooltip(grip ? nullptr : "Scroll bar");
        if (parent()) parent()->redraw();
    }

protected:
    void draw() override;

private:
    /* The SB_* codes of what the user holds. */
    enum Part { kLineUp, kLineDown, kPageUp, kPageDown, kThumb = 5, kNone = -1 };
    const bool upright;
    bool grip = false, disabled = false;
    int low = 0, high = 100, page = 0, pos = 0;
    int held = kNone, held_at = 0; /* where in the thumb */
    int track_pos = 0;
    bool tracking = false; /* the thumb is at track_pos */

    int length() const { return upright ? h() : w(); }
    int depth() const { return upright ? w() : h(); }
    /* A bar too short for both arrows and the thumb gives them what there is. */
    int arrow() const { return length() < 2 * scrollbar_w + 4 ? (length() - 4) / 2 : scrollbar_w; }
    int last() const { return page > 1 ? high - page + 1 : high; }
    bool moves() const { return !disabled && active_r() && last() > low && thumb_length() <= length() - 2 * arrow(); }
    int thumb_length() const {
        const int room = length() - 2 * arrow();
        if (page <= 0) return scrollbar_w;
        const int part = (int)((double)room * page / ((double)high - low + 1) + 0.5);
        return part < 8 ? 8 : part;
    }
    int thumb_start() const {
        const double part = ((double)(tracking ? track_pos : pos) - low) / ((double)last() - low);
        return arrow() + (int)(part * (length() - 2 * arrow() - thumb_length()) + 0.5);
    }
    int pointer() const { return upright ? Fl::event_y() - y() : Fl::event_x() - x(); }
    int part_at(int at) const;
    void send(int code, int position) const;
    void repeat();
    static void repeat_cb(void* self) { ((ZineScrollBar*)self)->repeat(); }
    static void settle_cb(void* self) {
        ((ZineScrollBar*)self)->tracking = false;
        ((ZineScrollBar*)self)->redraw();
    }
};
ZineScrollBar::~ZineScrollBar() {
    Fl::remove_timeout(repeat_cb, this);
    Fl::remove_timeout(settle_cb, this);
}

void ZineScrollBar::set(int min, int max, int page_size, int position, bool off) {
    low = min;
    high = max;
    page = page_size;
    pos = position;
    disabled = off;
    if (held != kThumb) tracking = false;
    redraw();
}

int ZineScrollBar::part_at(int at) const {
    if (at < arrow()) return kLineUp;
    if (at >= length() - arrow()) return kLineDown;
    if (at < thumb_start()) return kPageUp;
    return at >= thumb_start() + thumb_length() ? kPageDown : kThumb;
}

void ZineScrollBar::send(int code, int position) const { emit(FLTK_EVT_SCROLL + code, ctrl_id_of(this), position); }

/* Goes on while the pointer stays on the part: a page ends where the thumb gets to. */
void ZineScrollBar::repeat() {
    if (!moves()) return;
    if (Fl::event_inside(this) && part_at(pointer()) == held) send(held, pos);
    redraw();
    Fl::repeat_timeout(0.05, repeat_cb, this);
}

int ZineScrollBar::handle(int event) {
    switch (event) {
        case FL_ENTER:
        case FL_LEAVE: return 1;
        case FL_PUSH:
            if (grip) return 0;
            if (Fl::event_button() != FL_LEFT_MOUSE || !moves()) return 1;
            held = part_at(pointer());
            if (held == kThumb) {
                held_at = pointer() - thumb_start();
                track_pos = pos;
                tracking = true;
            } else {
                send(held, pos);
                Fl::add_timeout(0.3, repeat_cb, this);
            }
            redraw();
            return 1;
        case FL_DRAG: {
            const int room = length() - 2 * arrow() - thumb_length();
            if (held != kThumb || room <= 0) return 1;
            const double part = (double)(pointer() - held_at - arrow()) / room;
            const int to = low + (int)((part < 0 ? 0 : part > 1 ? 1 : part) * ((double)last() - low) + 0.5);
            if (to != track_pos) {
                track_pos = to;
                send(kThumb, to);
                redraw();
            }
            return 1;
        }
        case FL_RELEASE: {
            Fl::remove_timeout(repeat_cb, this);
            const int was = held;
            held = kNone;
            if (was == kNone) return 1;
            if (was == kThumb) {
                send(4, track_pos); /* SB_THUMBPOSITION */
                /* The guest puts the thumb there, or leaves it where it was. */
                Fl::add_timeout(0.2, settle_cb, this);
            }
            send(8, pos); /* SB_ENDSCROLL */
            redraw();
            return 1;
        }
        default: return 0;
    }
}

void ZineScrollBar::draw() {
    if (grip) {
        if (window() == g_window) fl_rectf(x(), y(), w(), h(), sys_face); /* in a dialog a button may reach below it */
        return draw_grip(x() + w() - 2, y() + h() - 2);
    }
    const int end = arrow(), deep = depth(), whole = length();
    /* A stretch of the bar from `from` to `to`. */
    const auto stretch = [&](int from, int to, bool pressed) {
        if (to <= from) return;
        if (upright) draw_track(x(), y() + from, deep, to - from, pressed ? sys_text : sys_face);
        else draw_track(x() + from, y(), to - from, deep, pressed ? sys_text : sys_face);
    };
    const bool on = moves();
    const int start = on ? thumb_start() : end, stop = on ? start + thumb_length() : end;
    stretch(end, start, held == kPageUp);
    stretch(stop, whole - end, held == kPageDown);
    if (on) {
        const int left = upright ? x() : x() + start, top = upright ? y() + start : y();
        const int wide = upright ? deep : stop - start, tall = upright ? stop - start : deep;
        fl_rectf(left, top, wide, tall, sys_face);
        edge_window(left, top, wide, tall);
    }
    const bool inside = Fl::event_inside(this);
    const int at = pointer();
    if (end <= 0) return;
    draw_arrow_button(x(), y(), upright ? deep : end, upright ? end : deep, upright ? kUp : kLeft, 4, held == kLineUp && inside && at < end, on);
    draw_arrow_button(upright ? x() : x() + whole - end, upright ? y() + whole - end : y(), upright ? deep : end, upright ? end : deep,
                      upright ? kDown : kRight, 4, held == kLineDown && inside && at >= whole - end, on);
}

/* A field that takes one key with its modifiers: "Ctrl + F5". */
class ZineHotkey : public Fl_Box {
public:
    ZineHotkey(int x, int y, int w, int h, const char* label) : Fl_Box(kEditBox, x, y, w, h, label) {
        era_text(this);
        color(sys_window);
        set_visible_focus();
    }
    ~ZineHotkey() override;
    int handle(int event) override;

protected:
    void draw() override;
};
ZineHotkey::~ZineHotkey() = default;

/* As src/win32/user32/hotkey.zig reads it. "" for a key that is no hot key. */
static std::string key_name(int key) {
    if (key > ' ' && key < 127) return std::string(1, (char)toupper(key));
    if (key > FL_F && key <= FL_F + 24) return "F" + std::to_string(key - FL_F);
    if (key >= FL_KP + '*' && key <= FL_KP + '9') return std::string("Num ") + (char)(key - FL_KP);
    static const struct { int key; const char* name; } names[] = {
        {' ', "Space"}, {FL_Pause, "Pause"}, {FL_Page_Up, "Page Up"}, {FL_Page_Down, "Page Down"}, {FL_End, "End"},
        {FL_Home, "Home"}, {FL_Left, "Left"}, {FL_Up, "Up"}, {FL_Right, "Right"}, {FL_Down, "Down"}, {FL_Insert, "Insert"},
        {FL_Delete, "Delete"}, {FL_Num_Lock, "Num Lock"}, {FL_Scroll_Lock, "Scroll Lock"},
    };
    for (const auto& named : names) if (named.key == key) return named.name;
    return "";
}

void ZineHotkey::draw() {
    draw_box();
    const std::string text = label() && *label() ? label() : "None";
    draw_text(text.c_str(), x() + 4, y() + 2, w() - 8, h() - 4, FL_ALIGN_LEFT, sys_window_text, active_r());
    fl_font(labelfont(), labelsize());
    if (Fl::focus() == this) draw_caret(this, x() + 5 + (int)fl_width(text.c_str()), y() + 4, h() - 8);
}

int ZineHotkey::handle(int event) {
    wake_caret(event);
    if (event == FL_PUSH) {
        take_focus();
        return 1;
    }
    if (event == FL_FOCUS || event == FL_UNFOCUS) return redraw(), 1;
    const int key = Fl::event_key();
    if (event != FL_KEYBOARD || key == FL_Tab) return Fl_Box::handle(event);
    if (key >= FL_Shift_L && key <= FL_Alt_R) return 1;
    std::string name;
    if (Fl::event_state(FL_CTRL)) name += "Ctrl + ";
    if (Fl::event_state(FL_SHIFT)) name += "Shift + ";
    if (Fl::event_state(FL_ALT)) name += "Alt + ";
    if (key == FL_BackSpace || key == FL_Escape || (key == FL_Delete && name.empty())) name = "None";
    else if (key_name(key).empty()) return 1;
    else name += key_name(key);
    copy_label(name.c_str());
    redraw();
    do_callback();
    return 1;
}

/* An IP address in four parts of up to three digits. The label is the whole, "" while
   every part is empty. */
class ZineAddress : public Fl_Box {
public:
    ZineAddress(int x, int y, int w, int h, const char* address) : Fl_Box(kEditBox, x, y, w, h, "") {
        era_text(this);
        color(sys_window);
        set_visible_focus();
        set_text(address);
    }
    ~ZineAddress() override;
    int handle(int event) override;
    void set_text(const char* address);

protected:
    void draw() override;

private:
    static const int dot_w = 4;
    std::string parts[4];
    size_t part = 0, caret = 0;
    bool selected = false; /* all of the part */

    int part_w() const { return (w() - 4 - 3 * dot_w) / 4; }
    int part_x(size_t at) const { return x() + 2 + (int)at * (w() - 4 + dot_w) / 4; }
    void go_to(size_t at, bool select) {
        part = at;
        caret = parts[at].size();
        selected = select && caret;
    }
    void erase() {
        if (selected) parts[part].clear();
        else if (caret < parts[part].size()) parts[part].erase(caret, 1);
        if (selected) caret = 0;
        selected = false;
    }
    void type(char digit);
    void changed();
};
ZineAddress::~ZineAddress() = default;

void ZineAddress::set_text(const char* address) {
    if (!strcmp(label(), address)) return;
    for (std::string& text : parts) {
        const size_t digits = strspn(address, "0123456789");
        text.assign(address, digits > 3 ? 3 : digits);
        address += digits;
        if (*address == '.') address++;
    }
    go_to(0, false);
    changed();
}

void ZineAddress::changed() {
    std::string whole = parts[0];
    for (size_t at = 1; at < 4; at++) whole += "." + parts[at];
    copy_label(whole == "..." ? "" : whole.c_str());
    redraw();
}

void ZineAddress::draw() {
    draw_box();
    const int top = y() + 2, high = h() - 4, wide = part_w();
    for (size_t at = 0; at < 4; at++) {
        const char* const text = parts[at].c_str();
        const bool here = at == part && Fl::focus() == this;
        fl_font(labelfont(), labelsize());
        const int text_w = (int)fl_width(text), text_h = line_height(labelfont(), labelsize());
        const int left = part_x(at) + (wide - text_w) / 2, line_y = top + (high - text_h) / 2;
        if (here && selected) fl_rectf(left, line_y, text_w, text_h, sys_sel);
        draw_text(text, left, top, text_w + 1, high, FL_ALIGN_LEFT, here && selected ? FL_WHITE : (Fl_Color)sys_window_text, active_r(), labelfont(), labelsize());
        if (here && !selected) draw_caret(this, left + (int)fl_width(text, (int)caret), line_y, text_h);
        if (at < 3) draw_text(".", part_x(at) + wide, top, dot_w, high, FL_ALIGN_CENTER, sys_window_text, active_r(), labelfont(), labelsize());
    }
}

/* A full part passes the caret on. */
void ZineAddress::type(char digit) {
    if (selected) erase();
    std::string& text = parts[part];
    if (text.size() == 3) return;
    text.insert(caret++, 1, digit);
    if (atoi(text.c_str()) > 255) text = "255";
    if (text.size() == 3 && part < 3) go_to(part + 1, true);
}

int ZineAddress::handle(int event) {
    wake_caret(event);
    if (event == FL_PUSH) {
        take_focus();
        size_t at = 0;
        while (at < 3 && Fl::event_x() >= part_x(at + 1) - dot_w / 2) at++;
        go_to(at, false);
        return redraw(), 1;
    }
    if (event == FL_FOCUS) {
        if (Fl::event() == FL_KEYBOARD || Fl::event() == FL_SHORTCUT) go_to(0, true);
        return redraw(), 1;
    }
    if (event == FL_UNFOCUS) return redraw(), 1;
    if (event != FL_KEYBOARD || Fl::event_state(FL_ALT)) return Fl_Box::handle(event);
    const int key = Fl::event_key();
    const char typed = Fl::event_text()[0];
    const std::string before = label();
    switch (key) {
        case FL_Left:
            if (selected) caret = 0;
            else if (caret) caret--;
            else if (part) go_to(part - 1, false);
            selected = false;
            break;
        case FL_Right:
            if (!selected && caret < parts[part].size()) caret++;
            else if (!selected && part < 3) {
                part++;
                caret = 0;
            }
            selected = false;
            break;
        case FL_Home:
            go_to(0, false);
            caret = 0;
            break;
        case FL_End: go_to(3, false); break;
        case FL_Delete: erase(); break;
        case FL_BackSpace:
            if (!selected && !caret) {
                if (part) go_to(part - 1, false);
                break;
            }
            if (!selected) caret--;
            erase();
            break;
        default:
            if (Fl::event_state(FL_CTRL) && key == 'c') Fl::copy(label(), (int)strlen(label()), 1);
            else if (typed >= '0' && typed <= '9') type(typed);
            else if ((typed == '.' || typed == ' ') && !parts[part].empty() && part < 3) go_to(part + 1, true);
            else if (typed <= ' ' || typed == 127) return Fl_Box::handle(event); /* Tab, Enter, Escape */
    }
    changed();
    if (before != label()) do_callback();
    return 1;
}

static const int month_w = 190, month_h = 153; /* of a calendar */

/* A month, with a line for today under it. The label is the chosen day, as
   year-month-day. */
class ZineCalendar : public Fl_Box {
public:
    enum Hit { kNothing, kPage, kDay };

    ZineCalendar(int x, int y, int w, int h, Fl_Boxtype edge, unsigned window_style, const char* label)
        : Fl_Box(edge, x, y, w, h, ""), style(window_style) {
        era_text(this);
        color(sys_window);
        set_visible_focus();
        /* The guest's clock shows UTC. */
        const time_t now = time(nullptr);
        const tm* const local = gmtime(&now);
        today = noon(local->tm_year, local->tm_mon, local->tm_mday);
        set_day(label);
    }
    ~ZineCalendar() override;
    int handle(int event) override;
    /* What a press at the pointer does. */
    Hit press();
    /* One of the keys that move the choice or turn the page. */
    bool move_by_key();
    void set_day(const char* date) {
        int year = 0, month = 0, day = 0;
        const bool valid = date && sscanf(date, "%4d-%2d-%2d", &year, &month, &day) == 3 && month >= 1 && month <= 12 && day >= 1 && day <= 31;
        go_to(valid ? noon(year - 1900, month - 1, day) : today);
    }
    /* Noon of a day, which daylight saving does not move. */
    static tm noon(int year, int month, int day) {
        tm t = tm();
        t.tm_year = year;
        t.tm_mon = month;
        t.tm_mday = day;
        t.tm_hour = 12;
        t.tm_isdst = -1;
        mktime(&t);
        return t;
    }

protected:
    void draw() override;

private:
    static const int title_h = 30, day_h = 15, page_w = 21, page_h = 16;
    const unsigned style; /* MCS_* */
    tm today, chosen;
    int shown_year = 0, shown_month = 0;

    static bool same(const tm& a, const tm& b) { return a.tm_year == b.tm_year && a.tm_yday == b.tm_yday; }
    void go_to(const tm& day) {
        chosen = day;
        shown_year = day.tm_year;
        shown_month = day.tm_mon;
        char text[64];
        snprintf(text, sizeof text, "%04d-%02d-%02d", day.tm_year + 1900, day.tm_mon + 1, day.tm_mday);
        copy_label(text);
        redraw();
    }
    void turn(int months) {
        const tm first = noon(shown_year, shown_month + months, 1);
        shown_year = first.tm_year;
        shown_month = first.tm_mon;
        redraw();
    }
    int page() const { return days_x() + 5; }
    int column_w() const { return std::min(w() - Fl::box_dw(box()), month_w) / 7; }
    /* The month is in the middle of what is left over. */
    int days_x() const { return x() + (w() - 7 * column_w()) / 2; }
    int title_y() const { return y() + Fl::box_dy(box()) + std::max(h() - Fl::box_dh(box()) - month_h, 0) / 2; }
    int days_y() const { return title_y() + title_h + day_h; }
    tm day_at(int cell) const { return noon(shown_year, shown_month, 1 - noon(shown_year, shown_month, 1).tm_wday + cell); }
};
ZineCalendar::~ZineCalendar() = default;

/* The ring around today, as if drawn with a pen. A '+' is half red. */
static const Fl_Color ring_red = 0xFF000000;
static const char* const kRing[15] = {
    "",
    "      .+###########+",
    "    +#####++++++#####+",
    "   ###+            .###.",
    "  ##.                 ##.",
    " +#.                   ##",
    " ##                    .#.",
    " ##                    .#.",
    " +#                    +#",
    "  ##                  .##",
    "  .##.               +##",
    "   .###+           +###",
    "     +#####+++++#####+",
    "       .+#########+.",
    "",
};
static void draw_ring(int left, int top) {
    const Fl_Color half = fl_color_average(ring_red, sys_window, 0.5f);
    for (int row = 0; row < 15; row++) {
        for (int i = 0; kRing[row][i]; i++) {
            if (kRing[row][i] == '#' || kRing[row][i] == '+') fl_rectf(left + i, top + row, 1, 1, kRing[row][i] == '#' ? ring_red : half);
        }
    }
}

void ZineCalendar::draw() {
    draw_box();
    const int left = days_x(), top = title_y(), width = 7 * column_w();
    fl_push_clip(x() + Fl::box_dx(box()), y() + Fl::box_dy(box()), w() - Fl::box_dw(box()), h() - Fl::box_dh(box()));
    /* The bar has the width of the month, and what a column leaves of it. */
    const int bar = std::min(w() - Fl::box_dw(box()), month_w), bar_x = x() + (w() - bar) / 2;
    fl_rectf(bar_x, top, bar, title_h, sys_title);
    const tm first = noon(shown_year, shown_month, 1);
    char text[64];
    strftime(text, sizeof text, "%B %Y", &first);
    draw_text(text, bar_x, top, bar, title_h, FL_ALIGN_CENTER, sys_title_text, true, FL_HELVETICA_BOLD);
    draw_arrow_button(page(), top + 7, page_w, page_h, kLeft, 4, false);
    draw_arrow_button(left + width - 5 - page_w, top + 7, page_w, page_h, kRight, 4, false);
    for (int column = 0; column < 7; column++) {
        const tm day = day_at(column);
        strftime(text, sizeof text, "%a", &day);
        draw_text(text, left + column * column_w(), top + title_h, column_w(), day_h - 1, FL_ALIGN_CENTER, sys_hot);
    }
    fl_rectf(bar_x + 4, top + title_h + day_h - 1, bar - 8, 1, sys_window_text);
    for (int cell = 0; cell < 42; cell++) {
        const tm day = day_at(cell);
        const int cell_x = left + cell % 7 * column_w(), cell_y = days_y() + cell / 7 * day_h;
        const bool marked = same(day, chosen);
        for (int row = 0; marked && row < 12; row++) { /* a disc */
            const double from_middle = (row - 5.5) / 5.9;
            const int half = (int)(11.9 * std::sqrt(1 - from_middle * from_middle) + 0.5);
            fl_rectf(cell_x + column_w() / 2 - half, cell_y + 1 + row, 2 * half, 1, sys_title);
        }
        if (marked && Fl::focus() == this) draw_focus_dots(cell_x, cell_y, column_w(), 14, sys_window_text);
        if (same(day, today) && !(style & 8)) draw_ring(cell_x + (column_w() - 26) / 2, cell_y - 1); /* MCS_NOTODAYCIRCLE */
        snprintf(text, sizeof text, "%d", day.tm_mday);
        draw_text(text, cell_x, cell_y, column_w(), day_h - 1, FL_ALIGN_CENTER, marked ? sys_title_text : day.tm_mon == shown_month ? sys_window_text : sys_gray_text);
    }
    if (!(style & 0x10)) { /* MCS_NOTODAY */
        const int last = days_y() + 6 * day_h + 2;
        snprintf(text, sizeof text, "Today: %d/%d/%04d", today.tm_mon + 1, today.tm_mday, today.tm_year + 1900);
        if (!(style & 8)) draw_ring(left, last);
        draw_text(text, left + 31, last, width, day_h - 1, FL_ALIGN_LEFT, sys_window_text, true, FL_HELVETICA_BOLD);
    }
    fl_pop_clip();
}

ZineCalendar::Hit ZineCalendar::press() {
    const int across = Fl::event_x() - days_x(), down = Fl::event_y() - days_y();
    if (Fl::event_inside(page(), title_y() + 7, page_w, page_h)) return turn(-1), kPage;
    if (Fl::event_inside(days_x() + 7 * column_w() - 5 - page_w, title_y() + 7, page_w, page_h)) return turn(1), kPage;
    if (across < 0 || across >= 7 * column_w() || down < 0) return kNothing;
    if (down >= 6 * day_h) {
        if (style & 0x10) return kNothing;
        go_to(today);
    } else {
        go_to(day_at(down / day_h * 7 + across / column_w()));
    }
    return kDay;
}

bool ZineCalendar::move_by_key() {
    int days = 0, months = 0;
    switch (Fl::event_key()) {
        case FL_Left: days = -1; break;
        case FL_Right: days = 1; break;
        case FL_Up: days = -7; break;
        case FL_Down: days = 7; break;
        case FL_Page_Up: months = -1; break;
        case FL_Page_Down: months = 1; break;
        case FL_Home: days = 1 - chosen.tm_mday; break;
        case FL_End: days = noon(chosen.tm_year, chosen.tm_mon + 1, 0).tm_mday - chosen.tm_mday; break;
        default: return false;
    }
    /* A shorter month ends the day before. */
    const int last = noon(chosen.tm_year, chosen.tm_mon + months + 1, 0).tm_mday;
    go_to(months ? noon(chosen.tm_year, chosen.tm_mon + months, std::min(chosen.tm_mday, last)) : noon(chosen.tm_year, chosen.tm_mon, chosen.tm_mday + days));
    return true;
}

int ZineCalendar::handle(int event) {
    if (event == FL_FOCUS || event == FL_UNFOCUS) return redraw(), 1;
    if (event == FL_PUSH && Fl::event_button() == FL_LEFT_MOUSE) {
        take_focus();
        if (press() == kDay) do_callback();
        return 1;
    }
    if (event != FL_KEYBOARD) return Fl_Box::handle(event);
    if (!move_by_key()) return 0;
    do_callback();
    return 1;
}

/* A date and time picker: the fields of a format, one of which the keyboard changes. The
   label is the value, as "year-month-day hour:minute:second", and empty for none. */
class ZineDate : public Fl_Widget {
public:
    ZineDate(int x, int y, int w, int h, unsigned window_style, const char* text);
    ~ZineDate() override;
    int handle(int event) override;
    void set_value(const char* text);
    /* As GetDateFormat and GetTimeFormat have them. An empty one is that of the style. */
    void set_format(const char* format);

protected:
    void draw() override;

private:
    struct Part {
        char kind; /* its letter in the format, 0 for a text */
        int letters;
        std::string text;
    };
    enum { kUpDown = 1, kMayBeNone = 2, kLong = 4, kTime = 8, kAtRight = 0x20 }; /* DTS_* */
    enum Order { kYear, kMonth, kDayOf, kHour, kMinute, kSecond };
    const unsigned style;
    std::vector<Part> parts;
    int at[6]; /* by Order; the months and days count from 1 */
    bool none = false, dropped = false;
    int field = -1; /* the part that the keyboard changes; -1 for the check box */
    int held = -1;  /* the arrow that is down: 0 for up, 1 for down */
    std::string typed;

    static int number_of(char kind);
    std::string shown(const Part& part) const;
    int text_x() const { return x() + 4 + (style & kMayBeNone ? 17 : 0); }
    int button_x() const { return x() + w() - 2 - scrollbar_w; }
    int most(int which, char kind) const;
    void change_to(int which, int to);
    void step(int by);
    void type(char digit);
    void end_typing();
    bool go(int by);
    void set_none(bool to);
    void changed(bool report);
    void drop();
    int half_at_pointer() const { return !Fl::event_inside(button_x(), y() + 2, scrollbar_w, h() - 4) ? -1 : Fl::event_y() < y() + h() / 2 ? 0 : 1; }
    static void repeat_cb(void* self) {
        ZineDate* const date = (ZineDate*)self;
        if (date->half_at_pointer() == date->held) date->step(date->held ? -1 : 1);
        Fl::repeat_timeout(0.1, repeat_cb, self);
    }
};
ZineDate::~ZineDate() { Fl::remove_timeout(repeat_cb, this); }

ZineDate::ZineDate(int x, int y, int w, int h, unsigned window_style, const char* text) : Fl_Widget(x, y, w, h), style(window_style) {
    box(FL_DOWN_BOX);
    era_text(this);
    color(sys_window);
    const time_t now = time(nullptr);
    const tm* const local = gmtime(&now);
    const int today[6] = {local->tm_year + 1900, local->tm_mon + 1, local->tm_mday, local->tm_hour, local->tm_min, std::min(local->tm_sec, 59)};
    std::copy(today, today + 6, at);
    set_format("");
    changed(false);
    if (*text) set_value(text);
}

void ZineDate::set_value(const char* text) {
    int to[6] = {};
    none = !*text;
    const int read = sscanf(text, "%5d-%2d-%2d %2d:%2d:%2d", to, to + 1, to + 2, to + 3, to + 4, to + 5);
    if (!none && read < 3) return;
    std::copy(to, to + (none ? 0 : read), at);
    typed.clear();
    changed(false);
}

void ZineDate::set_format(const char* format) {
    if (!*format) format = style & kTime && style & kUpDown ? "h:mm:ss tt" : (style & (kLong | kTime)) == kLong ? "dddd, MMMM dd, yyyy" : "M/d/yyyy";
    parts.clear();
    const auto literal = [this](const std::string& text) {
        if (!parts.empty() && !parts.back().kind) parts.back().text += text;
        else parts.push_back({0, 0, text});
    };
    while (*format) {
        if (*format == '\'') { /* 'text', where '' is one quote */
            const char* const end = strchr(format + 1, '\'');
            const std::string text(format + 1, end ? (size_t)(end - format - 1) : strlen(format + 1));
            literal(end && text.empty() ? "'" : text);
            format += text.size() + (end ? 2 : 1);
            continue;
        }
        if (!strchr("dMyhHmst", *format)) { /* an X is a field of the program */
            if (*format != 'X') literal(std::string(1, *format));
            format++;
            continue;
        }
        int letters = 0;
        const char kind = *format;
        for (; *format == kind; format++) letters++;
        parts.push_back({kind, letters, {}});
    }
    typed.clear();
    field = style & kMayBeNone ? -1 : 0;
    if (field == 0 && (parts.empty() || !parts[0].kind)) field = -1;
    if (field < 0 && !(style & kMayBeNone)) go(1);
    redraw();
}

int ZineDate::number_of(char kind) {
    switch (kind) {
        case 'y': return kYear;
        case 'M': return kMonth;
        case 'd': return kDayOf;
        case 'm': return kMinute;
        case 's': return kSecond;
        default: return kHour;
    }
}

std::string ZineDate::shown(const Part& part) const {
    if (!part.kind) return part.text;
    if (!typed.empty() && field >= 0 && &part == &parts[(size_t)field]) return typed;
    char text[64] = "";
    const int which = number_of(part.kind);
    const int number = part.kind == 'h' ? (at[kHour] + 11) % 12 + 1 : part.kind == 'y' && part.letters <= 2 ? at[kYear] % 100 : at[which];
    const tm day = ZineCalendar::noon(at[kYear] - 1900, at[kMonth] - 1, at[kDayOf]);
    if (part.kind == 't') snprintf(text, sizeof text, "%.*s", part.letters, at[kHour] < 12 ? "AM" : "PM");
    else if (part.kind == 'd' && part.letters == 3) strftime(text, sizeof text, "%a", &day);
    else if (part.kind == 'd' && part.letters > 3) strftime(text, sizeof text, "%A", &day);
    else if (part.kind == 'M' && part.letters == 3) strftime(text, sizeof text, "%b", &day);
    else if (part.kind == 'M' && part.letters > 3) strftime(text, sizeof text, "%B", &day);
    else snprintf(text, sizeof text, "%0*d", part.letters, number);
    return text;
}

/* The highest number of a field. */
int ZineDate::most(int which, char kind) const {
    switch (which) {
        case kYear: return 9999;
        case kMonth: return 12;
        case kDayOf: return ZineCalendar::noon(at[kYear] - 1900, at[kMonth], 0).tm_mday;
        case kHour: return kind == 'h' ? 12 : 23;
        default: return 59;
    }
}

void ZineDate::change_to(int which, int to) {
    at[which] = to;
    at[kDayOf] = std::min(at[kDayOf], most(kDayOf, 'd'));
    changed(true);
}

void ZineDate::changed(bool report) {
    char text[64] = "";
    if (!none) snprintf(text, sizeof text, "%04d-%02d-%02d %02d:%02d:%02d", at[kYear], at[kMonth], at[kDayOf], at[kHour], at[kMinute], at[kSecond]);
    copy_label(text);
    redraw();
    if (report) do_callback();
}

void ZineDate::set_none(bool to) {
    if (!(style & kMayBeNone) || none == to) return;
    none = to;
    changed(true);
}

/* Counts the field up or down, around its ends. */
void ZineDate::step(int by) {
    end_typing();
    if (field < 0 || none) return;
    const char kind = parts[(size_t)field].kind;
    const int which = number_of(kind), low = which < kHour, high = kind == 't' || kind == 'h' ? 23 : most(which, kind);
    int to = at[which] + by * (kind == 't' ? 12 : 1);
    if (which == kYear) to = std::max(std::min(to, high), 1601);
    else if (to > high) to -= high + 1 - low;
    else if (to < low) to += high + 1 - low;
    change_to(which, to);
}

void ZineDate::type(char digit) {
    const Part& part = parts[(size_t)field];
    if (part.kind == 't') return;
    const int which = number_of(part.kind), high = most(which, part.kind);
    typed += digit;
    if (atoi(typed.c_str()) > high) typed.assign(1, digit);
    redraw();
    if (typed.size() == (part.kind == 'y' && part.letters > 2 ? 4u : 2u) || (which != kYear && atoi(typed.c_str()) * 10 > high)) end_typing();
}

/* Takes the digits typed so far. */
void ZineDate::end_typing() {
    if (typed.empty() || field < 0) return;
    const char kind = parts[(size_t)field].kind;
    const int which = number_of(kind);
    int to = atoi(typed.c_str());
    const bool given = to > 0 || which > kDayOf;
    if (which == kYear && typed.size() <= 2) to += to < 30 ? 2000 : 1900;
    if (kind == 'h') to = to % 12 + (at[kHour] < 12 ? 0 : 12);
    typed.clear();
    redraw();
    if (given && (which != kYear || to >= 1601) && to != at[which]) change_to(which, to);
}

/* To the next field on that side, if there is one. */
bool ZineDate::go(int by) {
    end_typing();
    int to = field + by;
    while (to >= 0 && to < (int)parts.size() && !parts[(size_t)to].kind) to += by;
    if (to >= (int)parts.size() || to < -1 || (to == -1 && !(style & kMayBeNone))) return false;
    field = to;
    redraw();
    return true;
}

void ZineDate::draw() {
    const bool on = active_r() != 0, focused = Fl::focus() == this;
    fl_draw_box(box(), x(), y(), w(), h(), on ? sys_window : sys_face);
    const int row = y() + (h() - line_h) / 2, end = button_x() - 1;
    if (style & kMayBeNone) {
        const int side = 13, top = y() + (h() - side) / 2;
        draw_edge_box<edge_well>(x() + 4, top, side, side, on ? sys_window : sys_face);
        if (!none) draw_check_mark(x() + 7, top + 3, on ? sys_window_text : sys_gray_text);
        if (focused && field < 0) draw_focus_dots(x() + 3, top - 1, side + 2, side + 2);
    }
    fl_push_clip(text_x(), y() + 2, std::max(end - text_x(), 0), h() - 4);
    int left = text_x();
    for (size_t i = 0; i < parts.size(); i++) {
        const std::string text = shown(parts[i]);
        fl_font(FL_HELVETICA, font_size);
        const int width = (int)std::ceil(fl_width(text.c_str()));
        const bool marked = focused && !none && !dropped && (int)i == field;
        if (marked) fl_rectf(left - 1, row, width + 2, line_h, sys_sel);
        draw_text(text.c_str(), left, row, width + 1, line_h, FL_ALIGN_LEFT, marked ? sys_sel_text : on && !none ? sys_window_text : sys_gray_text);
        left += width;
    }
    fl_pop_clip();
    if (style & kUpDown) {
        const int high = h() - 4, down = held >= 0 && half_at_pointer() == held ? held : -1;
        draw_arrow_button(button_x(), y() + 2, scrollbar_w, high / 2, kUp, 3, down == 0, on && !none);
        draw_arrow_button(button_x(), y() + 2 + high / 2, scrollbar_w, high - high / 2, kDown, 3, down == 1, on && !none);
    } else {
        draw_arrow_button(button_x(), y() + 2, scrollbar_w, h() - 4, kDown, 4, dropped, on);
    }
}

int ZineDate::handle(int event) {
    switch (event) {
        case FL_ENTER:
        case FL_LEAVE: return 1;
        case FL_UNFOCUS: end_typing(); [[clang::fallthrough]];
        case FL_FOCUS: redraw(); return 1;
        case FL_PUSH: {
            if (Fl::event_button() != FL_LEFT_MOUSE) return 1;
            take_focus();
            end_typing();
            held = style & kUpDown ? half_at_pointer() : -1;
            if (held >= 0) {
                step(held ? -1 : 1);
                Fl::add_timeout(0.4, repeat_cb, this);
                return 1;
            }
            if (Fl::event_x() >= button_x()) {
                if (!(style & kUpDown)) drop();
                return 1;
            }
            if (style & kMayBeNone && Fl::event_x() < text_x() - 1) {
                field = -1;
                set_none(!none);
                redraw();
                return 1;
            }
            int left = text_x();
            fl_font(FL_HELVETICA, font_size);
            for (size_t i = 0; i < parts.size() && !none; i++) {
                if (parts[i].kind && (left <= Fl::event_x() || field < 0)) field = (int)i;
                left += (int)std::ceil(fl_width(shown(parts[i]).c_str()));
            }
            redraw();
            return 1;
        }
        case FL_DRAG: if (held >= 0) redraw(); return 1;
        case FL_RELEASE:
            Fl::remove_timeout(repeat_cb, this);
            held = -1;
            redraw();
            return 1;
        case FL_KEYBOARD: break;
        default: return Fl_Widget::handle(event);
    }
    const int key = Fl::event_key();
    if (!(style & kUpDown) && (key == FL_F + 4 || (Fl::event_state(FL_ALT) && (key == FL_Up || key == FL_Down)))) return drop(), 1;
    if (Fl::event_state(FL_CTRL | FL_ALT | FL_META)) return 0;
    switch (key) {
        case FL_Left: go(-1); return 1;
        case FL_Right: go(1); return 1;
        case FL_Up: step(1); return 1;
        case FL_Down: step(-1); return 1;
        case ' ': if (field < 0) set_none(!none); return 1;
        case FL_Home:
        case FL_End:
            end_typing();
            if (field >= 0 && !none && parts[(size_t)field].kind != 't') {
                const int which = number_of(parts[(size_t)field].kind);
                change_to(which, key == FL_End ? most(which, 'H') : which == kYear ? 1601 : which < kHour);
            }
            return 1;
        default: break;
    }
    const char typed_char = Fl::event_text()[0];
    if (field < 0 || none || typed_char <= ' ') return 0;
    const char kind = parts[(size_t)field].kind;
    const int letter = tolower(typed_char);
    if (typed_char >= '0' && typed_char <= '9') type(typed_char);
    else if (kind == 't' && (letter == 'a' || letter == 'p')) change_to(kHour, at[kHour] % 12 + (letter == 'p' ? 12 : 0));
    else if ((size_t)field + 1 < parts.size() && strchr(parts[(size_t)field + 1].text.c_str(), typed_char)) go(1);
    return 1;
}

/* The calendar under a date picker. */
class DateRun : public Popups {
public:
    ~DateRun() override;
    /* The day that was chosen, as ZineCalendar has it, "" for none. */
    std::string run(const Fl_Widget* of, bool at_right, const char* day);

protected:
    bool point(int event, int window, int x, int y) override;
    void type() override;

private:
    const Fl_Widget* from = nullptr;
    ZineCalendar* calendar = nullptr; /* in the window */
    bool chosen = false, done = false, closing = false;
};
DateRun::~DateRun() = default;

std::string DateRun::run(const Fl_Widget* of, bool at_right, const char* day) {
    from = of;
    begin(of->window());
    windows.emplace_back(new ZinePopup());
    ZinePopup* const popup = windows[0].get();
    popup->size(month_w + 2, month_h + 2);
    calendar = new ZineCalendar(0, 0, popup->w(), popup->h(), FL_BORDER_BOX, 0, day);
    popup->add(calendar);
    const int left = at_right ? of->x() + of->w() - popup->w() : of->x();
    popup->open(owner, left, of->y() + of->h(), left, of->y() - popup->h());
    wait();
    return done ? calendar->label() : "";
}

bool DateRun::point(int event, int window, int x, int y) {
    if (window == 0) {
        Fl::e_x = x;
        Fl::e_y = y;
        if (event == FL_PUSH) chosen = calendar->press() == ZineCalendar::kDay;
        done = event == FL_RELEASE && chosen;
        if (done) close();
        return true;
    }
    const bool on_box = window == kOwner && x >= from->x() && x < from->x() + from->w() && y >= from->y() && y < from->y() + from->h();
    if (event == FL_PUSH && !on_box) return false;
    if (event == FL_PUSH) closing = true;
    if (event == FL_RELEASE && closing) close();
    return true;
}

void DateRun::type() {
    const int key = Fl::event_key();
    if (!Fl::event_state(FL_ALT) && calendar->move_by_key()) return;
    done = key == FL_Enter || key == FL_KP_Enter || key == FL_Tab || key == FL_F + 4 || key == FL_Up || key == FL_Down;
    if (done || key == FL_Escape) close();
}

void ZineDate::drop() {
    Fl_Widget_Tracker self(this);
    end_typing();
    char day[32];
    snprintf(day, sizeof day, "%04d-%02d-%02d", at[kYear], at[kMonth], at[kDayOf]);
    std::string picked;
    {
        const OpenMenu open(this);
        dropped = true;
        redraw();
        picked = DateRun().run(this, style & kAtRight, day);
        if (!self.deleted()) dropped = false;
    }
    if (self.deleted()) return;
    redraw();
    int to[3];
    if (sscanf(picked.c_str(), "%5d-%2d-%2d", to, to + 1, to + 2) != 3 || (picked == day && !none)) return;
    none = false;
    std::copy(to, to + 3, at);
    changed(true);
}

/* A group box: an etched line around the controls, with the caption in it. FLTK
   draws the window again under a box of no type whose caption changes. */
class ZineGroup : public Fl_Box {
public:
    ZineGroup(int x, int y, int w, int h, const char* label) : Fl_Box(FL_NO_BOX, x, y, w, h, label) {
        era_text(this);
        shortcut_label(1);
    }
    ~ZineGroup() override;
    int handle(int event) override { return event == FL_SHORTCUT ? focus_after(this) : Fl_Box::handle(event); }

protected:
    void draw() override;
};
ZineGroup::~ZineGroup() = default;
void ZineGroup::draw() {
    const LabelInk ink_of_label(this);
    const int line = line_height(labelfont(), labelsize());
    edge_etched(x(), y() + line / 2, w(), h() - line / 2);
    if (!label() || !*label()) return;
    fl_font(labelfont(), labelsize());
    const int text_w = (int)(fl_width(without_mnemonics(label()).c_str()) + 0.5);
    fl_rectf(x() + 7, y(), text_w + 4, line, color());
    draw_label(x() + 9, y(), text_w, line, FL_ALIGN_LEFT);
}

/* A text cut to `w` pixels, with an ellipsis for what is missing. */
static std::string fit_text(const std::string& text, int w, Fl_Font font = FL_HELVETICA, int size = font_size) {
    fl_font(font, size);
    if ((int)fl_width(text.c_str()) <= w) return text;
    size_t length = text.size();
    std::string cut;
    do {
        while (length && (text[--length] & 0xC0) == 0x80) {}
        cut = text.substr(0, length) + "...";
    } while (length && (int)fl_width(cut.c_str()) > w);
    return cut;
}

static void draw_header_cell(const std::string& name, int x, int y, int w, int h, Fl_Align align, bool pressed) {
    fl_push_clip(x, y, w, h);
    fl_rectf(x, y, w, h, sys_face);
    if (pressed) draw_frame(x, y, w, h, sys_shadow, sys_shadow);
    else edge_button(x, y, w, h);
    const int side = cell_side + pressed, text_w = w - 2 * cell_side;
    draw_text(fit_text(name, text_w).c_str(), x + side, y + pressed, text_w, h - 1, align, sys_text);
    fl_pop_clip();
}

/* The columns of a header control: one raised cell for each line of its text. The
   last one fills the rest. */
class ZineHeader : public Fl_Box {
public:
    ZineHeader(int x, int y, int w, int h, const char* label) : Fl_Box(FL_FLAT_BOX, x, y, w, h, label) { era_text(this); }
    ~ZineHeader() override;

protected:
    void draw() override;
};
ZineHeader::~ZineHeader() = default;
void ZineHeader::draw() {
    draw_box();
    int left = x();
    fl_push_clip(x(), y(), w(), h());
    for (const char* name = label(); name && *name;) {
        const size_t length = strcspn(name, "\n");
        const std::string cell(name, length);
        name += length + strspn(name + length, "\n");
        fl_font(labelfont(), labelsize());
        const int cell_w = *name ? (int)fl_width(cell.c_str()) + 14 : x() + w() - left;
        if (length) {
            draw_header_cell(cell, left, y(), cell_w, h(), FL_ALIGN_LEFT, false);
            left += cell_w;
        }
    }
    fl_pop_clip();
}

/* The status bar: sunken panes, and the size grip in the last one. Without panes
   its text is in one that fills the bar. */
class ZineStatusBar : public Fl_Box {
public:
    std::vector<std::string> panes;
    std::vector<int> edges; /* see fltk_statusbar_set_edges */

    explicit ZineStatusBar(const char* label) : Fl_Box(FL_FLAT_BOX, 0, 0, 0, 0, label) { era_text(this); }
    ~ZineStatusBar() override;

protected:
    void draw() override;
};
ZineStatusBar::~ZineStatusBar() = default;
void ZineStatusBar::draw() {
    draw_box();
    const int count = panes.empty() ? 1 : (int)panes.size(), top = y() + 2, height = h() - 2;
    for (int i = 0, left = 0; i < count && left < w(); i++) {
        int right = i == count - 1 ? w() : (i + 1) * (w() / count) - 2;
        if ((size_t)i < edges.size()) right = edges[(size_t)i] < 0 ? w() : std::min(edges[(size_t)i], w());
        const int width = std::max(right - left, 0);
        const char* text = panes.empty() ? label() : panes[(size_t)i].c_str();
        /* What is left under the grip is no pane. */
        if (width > (i ? grip_w : 2)) edge_sunken(x() + left, top, width, height);
        if (text) draw_text(text, x() + left + 3, top, width - (right > w() - grip_w ? grip_w + 3 : 4), height, FL_ALIGN_LEFT, labelcolor());
        left = right + 2;
    }
    draw_grip(x() + w() - 2, y() + h() - 2);
}

/* A progress bar: whole blocks, or one solid bar. */
class ZineProgress : public Fl_Progress {
public:
    ZineProgress(int x, int y, int w, int h, bool is_smooth) : Fl_Progress(x, y, w, h), smooth(is_smooth) {
        box(FL_THIN_DOWN_BOX);
        color(sys_face);
        selection_color(sys_sel);
    }
    ~ZineProgress() override;

protected:
    void draw() override;

private:
    bool smooth;
};
ZineProgress::~ZineProgress() = default;
void ZineProgress::draw() {
    draw_box();
    const int room = w() - 4;
    const float span = maximum() - minimum();
    const float part = span > 0 ? (value() - minimum()) / span : 0;
    const int filled = part >= 1 ? room : part > 0 ? (int)(part * room) : 0;
    if (smooth) fl_rectf(x() + 2, y() + 2, filled, h() - 4, selection_color());
    for (int at = 0; !smooth && at < filled; at += block_pitch) {
        const int block = room - at < block_w ? room - at : block_w; /* the last one of a full bar is cut */
        if (at + block <= filled) fl_rectf(x() + 2 + at, y() + 2, block, h() - 4, selection_color());
    }
}

/* A trackbar: a thumb on a channel, with ticks where it points. */
class ZineTrackbar : public Fl_Slider {
public:
    ZineTrackbar(int x, int y, int w, int h, unsigned style);
    ~ZineTrackbar() override;
    int handle(int event) override;
    void set_steps(int line_size, int page_size, int every) {
        line = line_size;
        page = page_size;
        tick = every;
        redraw();
    }

protected:
    void draw() override;

private:
    /* The SB_* codes of what the user does. */
    enum { kLineUp, kLineDown, kPageUp, kPageDown, kThumbPosition, kThumbTrack, kTop, kBottom, kEnd };
    const bool upright, both, before; /* the thumb points both ways, or up or left */
    const bool ticks, every_tick;
    int line = 1, page = 0, tick = 1;
    int held_at = -1; /* where in the thumb */

    int depth() const { return upright ? w() : h(); }
    int room() const { return (upright ? h() : w()) - 16 - thumb_w; }
    /* Where the thumb starts across the channel. Ticks take five pixels. */
    int across() const {
        const int space = depth() - thumb_h;
        if (both || space < 8) return space > 0 ? space / 2 : 0;
        return before ? 9 : 4;
    }
    int thumb_start() const {
        const double span = maximum() - minimum();
        const double part = span > 0 ? (value() - minimum()) / span : 0;
        return 8 + (int)((part < 0 ? 0 : part > 1 ? 1 : part) * room() + 0.5);
    }
    int pointer() const { return upright ? Fl::event_y() - y() : Fl::event_x() - x(); }
    void go(int code, double to);
    void turn_page(int code) { go(code, value() + (code == kPageUp ? -1 : 1) * (page > 0 ? page : (int)(maximum() - minimum()) / 5)); }
    /* Fills `length` along the channel by `thick` across it. */
    void dab(int along, int over, int length, int thick, Fl_Color c) const {
        if (upright) fl_rectf(x() + over, y() + along, thick, length, c);
        else fl_rectf(x() + along, y() + over, length, thick, c);
    }
    void draw_ticks(int over) const;
};
ZineTrackbar::~ZineTrackbar() = default;
ZineTrackbar::ZineTrackbar(int x, int y, int w, int h, unsigned style)
    : Fl_Slider(x, y, w, h), upright((style & 2) != 0), both((style & 8) != 0), before(!both && (style & 4) != 0), /* TBS_VERT, TBS_BOTH, TBS_TOP */
      ticks((style & 0x10) == 0), every_tick((style & 1) != 0) { /* TBS_NOTICKS, TBS_AUTOTICKS */
    box(FL_FLAT_BOX);
    color(sys_face);
    bounds(0, 100);
    value(0);
}

/* Moves the thumb and reports it. */
void ZineTrackbar::go(int code, double to) {
    value(clamp(to));
    redraw();
    emit(FLTK_EVT_SCROLL + code, ctrl_id_of(this), (int)value());
}

int ZineTrackbar::handle(int event) {
    const int at = pointer() - thumb_start();
    switch (event) {
        case FL_PUSH:
            if (Fl::event_button() != FL_LEFT_MOUSE) return 0;
            if (Fl::visible_focus()) Fl::focus(this);
            redraw();
            if (at >= 0 && at < thumb_w) held_at = at;
            else turn_page(at < 0 ? kPageUp : kPageDown);
            return 1;
        case FL_DRAG: {
            if (held_at < 0 || room() <= 0) return 1;
            const double to = minimum() + floor((double)(pointer() - held_at - 8) / room() * (maximum() - minimum()) + 0.5);
            if ((int)clamp(to) != (int)value()) go(kThumbTrack, to);
            return 1;
        }
        case FL_RELEASE:
            if (held_at >= 0) go(kThumbPosition, value());
            held_at = -1;
            go(kEnd, value());
            return 1;
        case FL_FOCUS:
        case FL_UNFOCUS: return redraw(), 1;
        case FL_KEYBOARD:
            switch (Fl::event_key()) {
                case FL_Left:
                case FL_Up: go(kLineUp, value() - line); break;
                case FL_Right:
                case FL_Down: go(kLineDown, value() + line); break;
                case FL_Page_Up: turn_page(kPageUp); break;
                case FL_Page_Down: turn_page(kPageDown); break;
                case FL_Home: go(kTop, minimum()); break;
                case FL_End: go(kBottom, maximum()); break;
                default: return 0;
            }
            go(kEnd, value());
            return 1;
        default: return Fl_Widget::handle(event);
    }
}

void ZineTrackbar::draw_ticks(int over) const {
    const double span = maximum() - minimum();
    const int middle = 8 + thumb_w / 2;
    dab(middle, over, 1, 4, sys_text);
    dab(middle + room(), over, 1, 4, sys_text);
    if (!every_tick || span <= 0) return;
    int last = 0;
    for (double at = tick; at < span; at += tick) {
        const int here = (int)(at / span * room() + 0.5);
        if (here == last) continue; /* closer than the pixels are */
        dab(middle + here, over, 1, 3, sys_text);
        last = here;
    }
}

void ZineTrackbar::draw() {
    draw_box();
    if (room() <= 0) return;
    const int top = across(), channel = top + (before ? thumb_h - 12 : both ? thumb_h / 2 - 2 : 8);
    if (upright) edge_well(x() + channel, y() + 8, 4, h() - 16);
    else edge_well(x() + 8, y() + channel, w() - 16, 4);
    if (ticks && !before) draw_ticks(top + thumb_h + 1);
    if (ticks && (before || both)) draw_ticks(top - 5);
    const int thumb = thumb_start();
    for (int row = 0; row < thumb_h; row++) {
        /* Sixteen full rows, then a point. */
        const int from_base = before ? thumb_h - 1 - row : row;
        const int in = both || from_base < 16 ? 0 : from_base - 15, width = thumb_w - 2 * in, over = top + row;
        const bool lit = row == 0 && !before, dark = (before || both) && row == thumb_h - 1, dim = (before || both) && row == thumb_h - 2;
        dab(thumb + in, over, width, 1, lit ? sys_hilight : dark ? sys_dk_shadow : dim ? sys_shadow : sys_face);
        if (!lit && !dark && width > 2) dab(thumb + in + width - 2, over, 1, 1, sys_shadow);
        if (!dark) dab(thumb + in, over, 1, 1, sys_hilight);
        dab(thumb + in + width - 1, over, 1, 1, sys_dk_shadow);
    }
    if (Fl::focus() == this) draw_focus_dots(x(), y(), w(), h());
}

/* The menu that the right button or the menu key opens for a field; the command chosen, or
   0. FLTK's own has three entries in the look of FLTK. */
enum EditCommand { kUndo = 1, kCut, kCopy, kPaste, kDelete, kSelectAll };
static bool menu_key() { return Fl::event_key() == FL_Menu || (Fl::event_key() == FL_F + 10 && Fl::event_shift()); }
static int pick_edit_command(const Fl_Widget* field, bool undo, bool writable, bool copies, bool selected, bool filled) {
    const auto off_unless = [](bool possible) { return possible ? 0 : FLTK_MENU_DISABLED; };
    fltk_menu_item("&Undo", kUndo, off_unless(undo) | FLTK_MENU_DIVIDER);
    fltk_menu_item("Cu&t", kCut, off_unless(writable && copies && selected));
    fltk_menu_item("&Copy", kCopy, off_unless(copies && selected));
    fltk_menu_item("&Paste", kPaste, off_unless(writable));
    fltk_menu_item("&Delete", kDelete, off_unless(writable && selected) | FLTK_MENU_DIVIDER);
    fltk_menu_item("Select &All", kSelectAll, off_unless(filled));
    if (Fl::event() == FL_KEYBOARD) return popup_menu(field->window(), field->x() + field->w() / 2, field->y() + field->h() / 2);
    return popup_menu(field->window(), Fl::event_x(), Fl::event_y());
}

static void run_edit_command(Fl_Input* in, int command) {
    const bool writable = !in->readonly(), plain = in->input_type() != FL_SECRET_INPUT;
    if ((command == kCut || command == kCopy) && plain) in->copy(1);
    if (command == kSelectAll) in->insert_position(in->size(), 0);
    if (!writable) return;
    if (command == kUndo) in->undo();
    if (command == kDelete || (command == kCut && plain)) in->cut();
    if (command == kPaste) Fl::paste(*in, 1);
}

static int run_edit_menu(Fl_Input* in) {
    in->take_focus();
    const bool writable = !in->readonly(), plain = in->input_type() != FL_SECRET_INPUT;
    run_edit_command(in, pick_edit_command(in, writable && in->can_undo(), writable, plain, in->mark() != in->insert_position(), in->size() > 0));
    return 1;
}
static bool asks_menu(int event) {
    return (event == FL_PUSH && Fl::event_button() == FL_RIGHT_MOUSE) || (event == FL_KEYBOARD && menu_key());
}

/* FLTK draws a CR as ^M; the renderer puts them back in what the user typed. */
static std::string without_cr(const char* text) {
    std::string out;
    for (; *text; text++) if (*text != '\r') out += *text;
    return out;
}

/* A field of one line. */
class ZineField : public Fl_Input {
public:
    bool keeps_selection = false; /* also without the focus: ES_NOHIDESEL */

    ZineField(int x, int y, int w, int h, Fl_Boxtype edge = kEditBox) : Fl_Input(x, y, w, h) { era_well(this, edge); }
    ~ZineField() override;
    int handle(int event) override;
    void select_all() { insert_position(size(), 0); }
    /* By the guest: the field shows its beginning. */
    void set_text(const char* text);

protected:
    void draw() override;
};
ZineField::~ZineField() = default;

/* All of it: FLTK clears the height of the font, and a semicolon reaches below. */
void ZineField::draw() {
    clear_damage(FL_DAMAGE_ALL);
    draw_box();
    const int left = x() + Fl::box_dx(box()), top = y() + Fl::box_dy(box()), wide = w() - Fl::box_dw(box()), high = h() - Fl::box_dh(box());
    const bool focused = Fl::focus() == this, marked = mark() != insert_position();
    if (marked || Fl::compose_state) return drawtext(left, top, wide, high, focused || keeps_selection);
    drawtext(left, top, wide, high, false);
    if (!focused) return;
    std::string before(value(), (size_t)insert_position());
    if (input_type() == FL_SECRET_INPUT) before.assign((size_t)fl_utf_nb_char((const unsigned char*)before.c_str(), (int)before.size()), '*');
    fl_font(textfont(), textsize());
    const int at = left + 1 + (int)(fl_width(before.c_str()) + 0.5) - (size() ? scroll_of(*this) : 0), line = fl_height();
    fl_push_clip(left, top, wide, high);
    draw_caret(this, at, top + (high - line) / 2, line);
    fl_pop_clip();
    fl_set_spot(textfont(), textsize(), at, top + (high + line) / 2 - fl_descent(), wide, high, window());
}
int ZineField::handle(int event) {
    wake_caret(event);
    if (asks_menu(event)) return run_edit_menu(this);
    if (event == FL_KEYBOARD && counts_by_key(this)) return 1;
    const int taken = Fl_Input::handle(event);
    if (event == FL_FOCUS && Fl::event() == FL_SHORTCUT) select_all(); /* by the mnemonic of its caption */
    return taken;
}

void ZineField::set_text(const char* text) {
    value(without_cr(text).c_str());
    insert_position(0);
}

static void use_font(ZineField* field, Fl_Font font, int size) {
    field->textfont(font);
    field->textsize(size);
}

/* A field of several lines. The callback reports what the user changes, not the guest.
   An edit control always shows the scroll bars its style asks for, grey while everything
   fits. A rich edit control shows them when it needs them. */
class ZineEditor : public Fl_Text_Editor {
public:
    bool read_only = false;

    /* The user can type up to `limit` bytes. */
    ZineEditor(int x, int y, int w, int h, int limit, unsigned style, bool rich = false);
    ~ZineEditor() override;
    int handle(int event) override;
    void resize(int x, int y, int w, int h) override;
    std::string text();
    void set_text(const char* text);
    void select(int start, int end);
    void get_selection(int& start, int& end);
    void replace_selection(const char* text);
    void set_limit(int limit) { most = limit; }
    void run_reported(int command); /* and tells the guest of a new text */
    void use_font(Fl_Font font, int size) {
        textfont(font);
        textsize(size);
        wrap();
        redraw();
    }

protected:
    void draw() override;

private:
    int take(int event);
    int selected_length();
    void run_menu();
    void run(int command);
    void draw_cut_descenders();
    void clear_line_ends();
    void place_bars();
    void draw_bars();
    void wrap();
    static bool idle(const Fl_Scrollbar& bar) { return bar.maximum() <= bar.minimum(); }
    Fl_Text_Buffer content;
    int most;
    const bool keeps_selection; /* also without the focus: ES_NOHIDESEL */
    const bool upright, flat; /* the scroll bars that are always there */
    const bool wraps;
    bool changed = false;
};
ZineEditor::ZineEditor(int x, int y, int w, int h, int limit, unsigned style, bool rich)
    : Fl_Text_Editor(x, y, w, h), most(limit), keeps_selection(style & 0x100),
      upright(!rich && (style & 0x200000)), flat(!rich && (style & 0x100000)), /* WS_VSCROLL, WS_HSCROLL */
      wraps(!(style & 0x100080)) { /* nor ES_AUTOHSCROLL */
    era_well(this, upright || flat ? (Fl_Boxtype)(kBarredBox + upright + 2 * flat) : kLinesBox);
    if (!rich) scrollbar_align(0);
    era_scrollbar(*mVScrollBar);
    era_scrollbar(*mHScrollBar);
    when(FL_WHEN_NEVER); /* see handle() */
    buffer(&content);
    content.add_modify_callback([](int, int inserted, int deleted, int, const char*, void* self) {
        if (inserted || deleted) ((ZineEditor*)self)->changed = true;
    }, this);
    hide_cursor(); /* see draw() */
    wrap();
}
/* The base class reads the buffer, which ends before it. */
ZineEditor::~ZineEditor() { buffer(nullptr); }

/* In a width of its own: at WRAP_AT_BOUNDS FLTK makes room for a bar it was told to leave out. */
void ZineEditor::wrap() {
    if (!wraps) return;
    const int margins = 6; /* LEFT_MARGIN and RIGHT_MARGIN of Fl_Text_Display */
    if (scrollbar_align()) wrap_mode(WRAP_AT_BOUNDS, 0);
    else wrap_mode(WRAP_AT_PIXEL, std::max(1, w() - Fl::box_dw(box()) - margins));
}
void ZineEditor::resize(int x, int y, int w, int h) {
    const bool wider = w != this->w();
    Fl_Text_Editor::resize(x, y, w, h);
    if (wider) wrap();
}

int ZineEditor::handle(int event) {
    wake_caret(event);
    changed = false;
    const int taken = take(event);
    if (changed) do_callback();
    changed = false;
    return taken;
}
int ZineEditor::take(int event) {
    for (Fl_Scrollbar* const bar : {mVScrollBar, mHScrollBar}) {
        if ((event == FL_PUSH && bar->visible() && Fl::event_inside(bar) && idle(*bar)) || hold_short_bar(this, *bar, event)) return 1;
    }
    if (asks_menu(event) && (event == FL_KEYBOARD || Fl::event_inside(text_area.x, text_area.y, text_area.w, text_area.h))) {
        take_focus();
        run_menu();
        return 1;
    }
    if (read_only && (event == FL_PASTE || event == FL_KEYBOARD || event == FL_DND_ENTER)) {
        return event == FL_KEYBOARD ? Fl_Text_Display::handle(event) : 0;
    }
    const int room = most - content.length() + selected_length();
    if (event == FL_PASTE && Fl::event_text()) {
        const std::string text = without_cr(Fl::event_text());
        int fits = std::min((int)text.size(), std::max(0, room));
        while (fits > 0 && fits < (int)text.size() && (text[(size_t)fits] & 0xC0) == 0x80) fits--; /* whole characters */
        replace_selection(text.substr(0, (size_t)fits).c_str());
        changed = true;
        return 1;
    }
    if (event == FL_KEYBOARD && Fl::event_length() > room && ((unsigned char)Fl::event_text()[0] >= ' ' || Fl::event_text()[0] == '\r')) {
        fl_beep();
        return 1;
    }
    return Fl_Text_Editor::handle(event);
}
int ZineEditor::selected_length() {
    int start = 0, end = 0;
    return content.selection_position(&start, &end) ? end - start : 0;
}
void ZineEditor::run_menu() {
    run(pick_edit_command(this, !read_only && content.can_undo(), !read_only, true, selected_length() > 0, content.length() > 0));
}
void ZineEditor::run_reported(int command) {
    changed = false;
    run(command);
    if (changed) do_callback();
    changed = false;
}
void ZineEditor::run(int command) {
    if (read_only && command != kCopy && command != kSelectAll) return;
    switch (command) {
        case kUndo: kf_undo(0, this); break;
        case kCut: kf_cut(0, this); break;
        case kCopy: kf_copy(0, this); break;
        case kPaste: kf_paste(0, this); break;
        case kDelete: kf_delete(0, this); break;
        case kSelectAll: kf_select_all(0, this); break;
        default: break;
    }
}
std::string ZineEditor::text() {
    char* copy = content.text();
    const std::string out(copy ? copy : "");
    free(copy);
    return out;
}
void ZineEditor::set_text(const char* text) {
    content.text(without_cr(text).c_str());
    insert_position(0);
    scroll(1, 0);
    changed = false;
}
void ZineEditor::select(int start, int end) {
    if (start == end) content.unselect();
    else content.select(start, end);
    insert_position(end);
    show_insert_position();
}
/* Both are the caret's place when nothing is selected. */
void ZineEditor::get_selection(int& start, int& end) {
    if (!content.selection_position(&start, &end)) start = end = insert_position();
}
/* Leaves the caret behind the new text. */
void ZineEditor::replace_selection(const char* text) {
    int start = insert_position(), end = start;
    if (!content.selection_position(&start, &end)) start = end = insert_position();
    const std::string clean = without_cr(text);
    content.replace(start, end, clean.c_str());
    content.unselect();
    insert_position(start + (int)clean.size());
    show_insert_position();
    changed = false;
}
/* FLTK rounds the height of a line down to whole units and clips the text to it. On a
   scaled screen that can cut the last row of a descender: it goes over the line below. */
void ZineEditor::draw_cut_descenders() {
    int selected_from = 0, selected_to = 0;
    content.selection_position(&selected_from, &selected_to);
    const Fl_Color marked = selection_color();
    for (int line = 0; line < mNVisibleLines && mLineStarts[line] >= 0; line++) {
        const int below = text_area.y + (line + 1) * mMaxsize;
        if (below >= text_area.y + text_area.h) break;
        fl_push_clip(text_area.x, below, text_area.w, 1);
        const int end = mLineStarts[line] + vline_length(line);
        for (int at = mLineStarts[line]; at < end;) {
            const bool selected = at >= selected_from && at < selected_to;
            const int edge = selected ? selected_to : at < selected_from ? selected_from : end;
            char* run = content.text_range(at, std::min(edge, end));
            const int length = (int)strcspn(run, "\t\n");
            int left = 0, top = 0;
            if (length > 0 && position_to_xy(at, &left, &top)) {
                const Fl_Color ink = selected ? fl_contrast(textcolor(), marked) : textcolor();
                fl_color(active_r() ? ink : fl_inactive(ink));
                fl_font(textfont(), textsize());
                fl_draw(run, length, left, below - fl_descent());
            }
            free(run);
            at += std::max(1, length);
        }
        fl_pop_clip();
    }
}
/* FLTK marks a selected line break up to the edge, Windows not at all. */
void ZineEditor::clear_line_ends() {
    int from = 0, to = 0;
    if (!content.selection_position(&from, &to)) return;
    fl_push_clip(text_area.x, text_area.y, text_area.w + 1, text_area.h);
    for (int line = 0; line < mNVisibleLines && mLineStarts[line] >= 0; line++) {
        const int end = mLineStarts[line] + vline_length(line);
        int left = 0, top = 0;
        if (end < from || end >= to || !position_to_xy(end, &left, &top)) continue;
        const int row = text_area.y + line * mMaxsize;
        if (top != row) { /* a wrapped line, whose end starts the next */
            const int last = content.prev_char(end);
            char* const letter = content.text_range(last, end);
            position_to_xy(last, &left, &top);
            fl_font(textfont(), textsize());
            left += (int)(fl_width(letter) + 0.5);
            free(letter);
        }
        left = std::max(left, text_area.x);
        fl_rectf(left, row, text_area.x + text_area.w + 1 - left, mMaxsize, active_r() ? color() : fl_inactive(color()));
    }
    fl_pop_clip();
}
/* Lines are counted here because FLTK's range takes one that is cut off for a whole one. */
void ZineEditor::place_bars() {
    const int left = x() + 2, top = y() + 2, right = x() + w() - 2, bottom = y() + h() - 2, deep = scrollbar_w;
    if (upright) {
        const int whole = std::max(1, text_area.h / std::max(1, mMaxsize));
        mVScrollBar->resize(right - deep, top, deep, bottom - top - (flat ? deep : 0));
        mVScrollBar->value(mTopLineNum, whole, 1, mNBufferLines + 1);
        mVScrollBar->set_visible();
    }
    if (flat) {
        mHScrollBar->resize(left, bottom - deep, right - left - (upright ? deep : 0), deep);
        mHScrollBar->set_visible();
    }
}
void ZineEditor::draw_bars() {
    place_bars();
    for (Fl_Scrollbar* const bar : {mVScrollBar, mHScrollBar}) {
        if (!bar->visible()) continue;
        if (idle(*bar)) {
            draw_idle_bar(*bar);
            continue;
        }
        draw_child(*bar);
        draw_scroll_arrows(*bar);
    }
    if (upright && flat) fl_rectf(mVScrollBar->x(), mHScrollBar->y(), scrollbar_w, scrollbar_w, sys_face);
}
void ZineEditor::draw() {
    const bool scaled = fl_graphics_driver->scale() > 1.0f;
    if (scaled) damage(FL_DAMAGE_ALL); /* a part drawn again would clear descenders of the line above */
    Fl_Widget* const focus = Fl::focus();
    selection_color(focus == this || keeps_selection ? (Fl_Color)sys_sel : color());
    if (keeps_selection) focus_slot() = this; /* else FLTK makes it paler */
    Fl_Text_Editor::draw();
    focus_slot() = focus;
    if (scaled) draw_cut_descenders();
    clear_line_ends();
    int left = 0, top = 0;
    if (focus == this && !content.selected() && position_to_xy(insert_position(), &left, &top)) {
        fl_push_clip(text_area.x, text_area.y, text_area.w + 1, text_area.h);
        draw_caret(this, left, top, mMaxsize);
        fl_pop_clip();
    }
    const int whole = text_area.h / std::max(1, mMaxsize) * mMaxsize;
    if (whole > 0 && !scrollbar_align()) { /* an edit control shows no part of a line */
        const int under = text_area.y + whole;
        fl_rectf(x() + 2, under, w() - 4, y() + h() - 2 - under, active_r() ? color() : fl_inactive(color()));
    }
    draw_bars();
    edge_well(x(), y(), w(), h()); /* the margin of FLTK is over its left side */
}

/* The two arrows of an up-down control. With a buddy they stand inside its edge, and
   the guest keeps the number there. */
class ZineSpinner : public Fl_Widget {
public:
    int buddy = 0; /* its control id */
    bool idle = false; /* nothing to count */
    const bool by_keys; /* the arrow keys count in the buddy */

    ZineSpinner(int x, int y, int w, int h, unsigned style) /* UDS_ARROWKEYS, UDS_HORZ, UDS_ALIGNLEFT */
        : Fl_Widget(x, y, w, h), by_keys((style & 0x20) != 0), level((style & 0x40) != 0), at_left((style & 8) != 0) {}
    ~ZineSpinner() override;
    int handle(int event) override;
    void step(int down) const;

protected:
    void draw() override;

private:
    const bool level, at_left;
    int held = -1; /* 0 for up, 1 for down */

    /* The arrows without the edge they share with the buddy. */
    int inner_x() const { return x() + (buddy && at_left ? 2 : 0); }
    int inner_y() const { return y() + (buddy ? 2 : 0); }
    int inner_w() const { return w() - (buddy ? 2 : 0); }
    int inner_h() const { return h() - (buddy ? 4 : 0); }
    int half_at_pointer() const {
        if (level) return Fl::event_x() < inner_x() + inner_w() / 2 ? 1 : 0;
        return Fl::event_y() < inner_y() + inner_h() / 2 ? 0 : 1;
    }
    static void repeat_cb(void* self) {
        const ZineSpinner* const spin = (ZineSpinner*)self;
        if (Fl::event_inside(spin) && spin->half_at_pointer() == spin->held) spin->step(spin->held);
        Fl::repeat_timeout(0.05, repeat_cb, self);
    }
};
ZineSpinner::~ZineSpinner() { Fl::remove_timeout(repeat_cb, this); }

/* SB_LINEUP or SB_LINEDOWN: the guest counts. */
void ZineSpinner::step(int down) const { emit(FLTK_EVT_SCROLL + down, ctrl_id_of(this), 0); }

int ZineSpinner::handle(int event) {
    switch (event) {
        case FL_ENTER:
        case FL_LEAVE: return 1;
        case FL_PUSH: {
            if (Fl::event_button() != FL_LEFT_MOUSE || idle) return 0;
            Fl_Widget* const field = buddy ? find_ctrl(buddy) : this;
            if (field && Fl::focus() != field) field->take_focus();
            held = half_at_pointer();
            step(held);
            Fl::add_timeout(0.3, repeat_cb, this);
            redraw();
            return 1;
        }
        case FL_DRAG: redraw(); return 1;
        case FL_RELEASE:
            Fl::remove_timeout(repeat_cb, this);
            if (held >= 0) emit(FLTK_EVT_SCROLL + 8, ctrl_id_of(this), 0); /* SB_ENDSCROLL */
            held = -1;
            redraw();
            return 1;
        /* Without a field to go to, the arrow keys need the focus. */
        case FL_FOCUS:
        case FL_UNFOCUS: redraw(); return buddy ? 0 : 1;
        case FL_KEYBOARD:
            if (Fl::event_key() != FL_Up && Fl::event_key() != FL_Down) return 0;
            step(Fl::event_key() == FL_Down);
            return 1;
        default: return 0;
    }
}

void ZineSpinner::draw() {
    if (buddy) {
        /* The rest of the edge around the buddy: this covers the side of it. */
        fl_push_clip(x(), y(), w(), h());
        edge_well(at_left ? x() : x() - 8, y(), w() + 8, h());
        fl_pop_clip();
    }
    const int left = inner_x(), top = inner_y(), wide = inner_w(), high = inner_h();
    const int pressed = held >= 0 && Fl::event_inside(this) && half_at_pointer() == held ? held : -1;
    const bool on = active_r() && !idle;
    if (level) {
        draw_arrow_button(left, top, wide / 2, high, kLeft, 3, pressed == 1, on);
        draw_arrow_button(left + wide / 2, top, wide - wide / 2, high, kRight, 3, pressed == 0, on);
    } else {
        draw_arrow_button(left, top, wide, high / 2, kUp, 3, pressed == 0, on);
        draw_arrow_button(left, top + high / 2, wide, high - high / 2, kDown, 3, pressed == 1, on);
    }
    if (Fl::focus() == this) draw_focus_dots(x() + 2, y() + 2, w() - 4, h() - 4);
}

/* Whether the key is an arrow for the up-down control beside `field`. */
static bool counts_by_key(const Fl_Widget* field) {
    const int key = Fl::event_key();
    if (key != FL_Up && key != FL_Down) return false;
    for (int i = 0; i < g_ctrl_count; i++) {
        const ZineSpinner* const spin = as<ZineSpinner>(g_ctrls[i].widget);
        if (!spin || !spin->by_keys || !spin->buddy || find_ctrl(spin->buddy) != field) continue;
        spin->step(key == FL_Down);
        return true;
    }
    return false;
}

/* Whether `text` starts with the character of the key. */
static bool starts_as_typed(const char* text) {
    const char* const typed = Fl::event_text();
    if (Fl::event_state(FL_CTRL | FL_ALT | FL_META) || (unsigned char)*typed <= ' ' || *typed == 0x7F) return false;
    return strncasecmp(text, typed, strlen(typed)) == 0;
}

/* A list box, a list view or a tree view. A list view with columns has a tab
   between the texts of a row. */
static const int state_w = 16; /* of the check box or state image of a row */

struct RowShape { /* of renderer.zig */
    unsigned short parent;
    unsigned char open, parental;
    short images[2];
    unsigned short state;
};
static_assert(sizeof(RowShape) == 10, "RowShape in renderer.zig");

class ZineList : public Fl_Hold_Browser {
public:
    enum Kind { kBox, kView, kTree };
    enum TreeStyle { kButtons = 1, kLines = 2, kLinesAtRoot = 4 }; /* TVS_* */
    struct Column {
        std::string name;
        int width;
        Fl_Align align;
    };

    ZineList(int x, int y, int w, int h, Kind which = kBox, unsigned window_style = 0)
        : Fl_Hold_Browser(x, y, w, h), kind(which), style(window_style) {
        type(takes_several() ? FL_MULTI_BROWSER : FL_HOLD_BROWSER);
        era_well(this);
        ZineList::resize(x, y, w, h); /* by the height of a row */
        if (kind == kBox && !(style & 0x100000)) has_scrollbar(VERTICAL); /* WS_HSCROLL */
        era_scrollbar(scrollbar);
        era_scrollbar(hscrollbar);
        scrollbar.clear_visible(); /* until needed: a selection before the first draw counts them */
        hscrollbar.clear_visible();
        format_char(0); /* an '@' in an item is text */
        when(FL_WHEN_CHANGED); /* on the press: rows set before the release bring the guest's selection */
    }
    ~ZineList() override;
    int handle(int event) override;
    void use_font(Fl_Font font, int size) {
        textfont(font);
        if (size == textsize()) textsize(size + 1); /* FLTK measures the rows when the size changes */
        textsize(size);
    }
    /* A list box is as high as its whole rows. */
    void resize(int x, int y, int w, int h) override {
        if (kind == kBox && !(style & 0x100)) h -= std::max(h - 4, 0) % row_h(); /* LBS_NOINTEGRALHEIGHT */
        Fl_Hold_Browser::resize(x, y, w, h);
    }

protected:
    void draw() override;
    void item_draw(void* item, int x, int y, int w, int h) const override;
    int item_height(void* item) const override {
        if (in_grid()) return lineno(item) == head_of(lineno(item)) ? cell_h() : 0;
        return Fl_Hold_Browser::item_height(item) ? row_h() : 0;
    }
    int incr_height() const override { return cell_h(); }
    int item_width(void* item) const override { return has_columns() ? columns_w() : text_x(lineno(item)) + text_w(item) + 3; }
    /* Of every line: FLTK counts those it has drawn, and its scroll bar comes late. */
    int full_width() const override;
    int full_height() const override { return in_grid() ? std::min(grid_h, size()) * cell_h() : Fl_Hold_Browser::full_height(); }

public:
    /* Selects and shows the line that reads `wanted`, or none. */
    void select_text(const char* wanted);
    /* Selects and shows a line, counted from 1; 0 for none. */
    void select_row(int row);
    /* Selects and shows the item the guest counts as `index`, -1 for none. A list that takes
       several only gives it the focus: shape_rows selects. */
    void select_item(int index);
    /* What the guest calls the selected item, -1 for none. */
    int selected_item() const { return branches.empty() ? value() - 1 : value() ? branches[(size_t)value() - 1].item : -1; }
    void remove_all() {
        clear();
        branches.clear();
        images.clear();
        states.clear();
        measured = widest = 0;
    }
    /* Gives the rows their images and, in a tree, their place, see
       fltk_set_listbox_items. */
    void shape_rows(const unsigned char* shapes, int count);
    /* For the rows added after it. */
    void set_pictures(bool of_states, int width, int height, const unsigned char* rgba, int len);
    /* Scrolls to the item the guest counts as `index`. */
    void reveal_item(int index) {
        if (const int line = open_line(index)) show_line(line);
    }
    void scroll_to(int top, int across) {
        int left, above, width, height;
        bbox(left, above, width, height);
        vposition(std::max(std::min(top, full_height() - height), 0));
        hposition(across);
    }
    /* Only the report view of a list view shows them. */
    void set_columns(const std::vector<Column>& all, bool whole_rows, bool grid_lines);
    /* LVS_*, LBS_* or TVS_* */
    void set_style(unsigned window_style);

private:
    struct Branch {
        int item, level;
        unsigned more; /* bit n: the branch it is on at level n has another below */
        bool parent, open;
        int images[2]; /* see picture_at */
        int state;
    };
    /* By line. Empty for a list, and for a tree without the shape of its items. */
    std::vector<Branch> branches;
    const Branch* branch(int line) const { return line > 0 && (size_t)line <= branches.size() ? &branches[(size_t)line - 1] : nullptr; }
    /* Where the branch of a line at `level` starts. */
    int branch_x(int level) const { return (level - !(style & kLinesAtRoot)) * tree_indent; }
    void toggle(int line, bool open);
    void open_alone(int line);
    void hide_closed();
    int open_line(int index);
    int take(int event);

    std::vector<int> images, states; /* of a list view, by line */
    /* The images of the guest's list, and in a list view how they look selected. */
    std::vector<std::unique_ptr<Fl_RGB_Image>> pictures, tinted;
    int picture_w = 0, picture_h = 0;
    Fl_RGB_Image* picture_at(int line, bool selected) const;
    /* The images of the states. Without any, a state is a check box. */
    std::vector<std::unique_ptr<Fl_RGB_Image>> state_pictures;
    int state_at(int line) const { return branch(line) ? branch(line)->state : line > 0 && (size_t)line <= states.size() ? states[(size_t)line - 1] : 0; }
    /* What a state image takes in front of the picture. */
    int state_room(int line) const { return state_at(line) ? state_w : 0; }
    int state_x(int line) const { return kind == kTree ? name_x(line) - state_room(line) : 2; }
    void draw_state(int state, int x, int y, int height) const;
    /* Reports a click on the state image of a line, or the space bar. */
    bool check(int event);

    std::vector<Column> columns;
    bool full_row = false, ruled = false;
    bool has_columns() const { return kind == kView && (style & 3) == 1 && !columns.empty(); } /* LVS_REPORT */

    /* LVS_ICON, LVS_SMALLICON and LVS_LIST stand in a grid, the last from the top down. To
       FLTK the first item of a row is a line that draws the others too. */
    int grid_w = 1, grid_h = 1, cell_w = 1;
    bool in_grid() const { return kind == kView && (style & 3) != 1; }
    bool in_icons() const { return kind == kView && (style & 3) == 0; }
    bool in_columns() const { return kind == kView && (style & 3) == 3; }
    int cell_h() const { return in_icons() ? std::max(picture_h, 32) + 43 : row_h(); } /* SM_CYICONSPACING */
    int head_of(int line) const { return in_columns() ? (line - 1) % grid_h + 1 : (line - 1) / grid_w * grid_w + 1; }
    int column_of(int line) const { return !in_grid() ? 0 : in_columns() ? (line - 1) / grid_h : (line - 1) % grid_w; }
    int line_in(int head, int column) const {
        const int line = column < 0 || column >= grid_w ? 0 : head + column * (in_columns() ? grid_h : 1);
        return line <= size() ? line : 0;
    }
    void arrange();
    /* The label of an icon in lines, two at most without the focus. */
    std::vector<std::string> label_of(int line) const;
    void draw_icon(int line, int left, int top) const;
    /* The picture and the name of a line, what a click has to hit, in the coordinates of the
       whole list. */
    struct Spot { int left, top, right, bottom; };
    Spot spot_of(int line) const;
    int line_at_pointer();
    void show_line(int line);

    enum Choice { kOnly, kToggle, kRange, kAddRange, kFocus };
    bool takes_several() const { return kind == kView ? !(style & 4) : kind == kBox && (style & 0x808) != 0; } /* LVS_SINGLESEL, LBS_MULTIPLESEL, LBS_EXTENDEDSEL */
    bool several() const { return type() == FL_MULTI_BROWSER; }
    bool by_toggles() const { return kind == kBox && (style & 0x808) == 8; }
    int anchor = 1;       /* the other end of a range */
    int settle = 0;       /* a selected line that was pressed: alone selected on the release */
    bool banding = false; /* the pointer draws a frame around items */
    int band_x = 0, band_y = 0;
    void choose(int line, Choice how);
    void select_these(const std::vector<char>& wanted, int focus);
    int point(int event);
    int go_by_key(int line);
    void tell_key(int event);
    /* The column whose header the pointer holds, -1 for none, and where the drag
       of its right edge began, -1 for a click. */
    int held = -1, edge_from = -1;
    bool held_in = false; /* the pointer is still on the header it pressed */
    bool has_header() const { return box() == kReportBox; }
    int columns_w() const {
        int all = 0;
        for (const Column& c : columns) all += c.width;
        return all;
    }
    /* The column under the pointer in the header, or the one whose right edge it
       is on; -1 for none. */
    int header_at(bool& on_edge) const;
    int handle_header(int event);
    int line_of_key() const;
    void draw_header(int left, int width) const;
    void draw_line(void* item, int left, int top, int width, int height) const;
    void draw_rules() const;
    void draw_focus_row() const;
    void draw_cells(void* item, int left, int top, int height, bool marked) const;
    bool shows_selection() const { return Fl::focus() == this || kind == kBox; }
    /* Of a text; without the white shadow that a disabled label has. */
    Fl_Color ink(bool marked) const { return !active_r() ? sys_gray_text : marked ? sys_sel_text : textcolor(); }

    virtual void report(int event, int detail) { emit(event, ctrl_id_of(this), detail); }
    int row_h() const {
        const int line = line_height(textfont(), textsize()), least = states.empty() ? picture_h : std::max(picture_h, state_w);
        return kind == kBox ? line : kind == kView ? std::max(line, least) + 1 : std::max(line + 3, least);
    }
    /* Where the picture or the name of a tree's line starts, the selection of any and its text. */
    int name_x(int line) const { return branch_x(branch(line) ? branch(line)->level : 0) + tree_branch_w + state_room(line); }
    int picture_x(int line) const { return kind == kTree ? name_x(line) : 2 + state_room(line); }
    int mark_x(int line) const { return kind == kTree ? name_x(line) + (picture_w ? picture_w + 3 : 0) : picture_x(line) + (picture_w ? picture_w + 2 : 0); }
    int text_x(int line) const { return kind == kBox ? 2 : mark_x(line) + (kind == kTree ? 3 : 2); }
    /* Without its columns a row of a list view shows its name only. */
    std::string name_of(void* item) const {
        const char* const row = item_text(item);
        return std::string(row, kind == kView ? strcspn(row, "\t") : strlen(row));
    }
    int text_w(void* item) const {
        fl_font(textfont(), textsize());
        return (int)fl_width(name_of(item).c_str()) + 1;
    }
    /* The part of a row that is marked when it is selected. */
    void mark_of(void* item, int& from, int& to) const;
    Kind kind;
    unsigned style;
    mutable int measured = 0, widest = 0; /* lines so far */
};
ZineList::~ZineList() = default;

void ZineList::mark_of(void* item, int& from, int& to) const {
    from = mark_x(lineno(item));
    to = from + text_w(item) + (kind == kTree ? 6 : 4);
    if (in_grid()) to = std::min(to, cell_w - 1);
    if (!has_columns()) return;
    to = full_row ? columns_w() : std::min(to, columns[0].width);
}

int ZineList::full_width() const {
    if (has_columns()) return columns_w();
    if (in_grid()) return in_columns() ? grid_w * cell_w : 0;
    while (measured < size()) {
        if (visible(++measured)) widest = std::max(widest, item_width(item_at(measured)));
    }
    return widest;
}

void ZineList::select_text(const char* wanted) {
    int row = 1;
    while (row <= size() && strcasecmp(text(row), wanted) != 0) row++;
    select_row(row);
}

void ZineList::select_row(int row) {
    deselect();
    if (row < 1 || row > size()) return;
    value(row);
    if (in_grid()) show_line(row);
    else if (!displayed(row)) middleline(row);
}

/* The line of an item, 0 for none. The branches it is in are opened. */
int ZineList::open_line(int index) {
    if (branches.empty()) return index >= 0 && index < size() ? index + 1 : 0;
    int line = size();
    while (line && branches[(size_t)line - 1].item != index) line--;
    for (int above = line - 1, level = line ? branches[(size_t)line - 1].level : 0; above > 0 && level > 0; above--) {
        if (branches[(size_t)above - 1].level >= level) continue;
        level = branches[(size_t)above - 1].level;
        branches[(size_t)above - 1].open = true;
    }
    hide_closed();
    return line;
}

void ZineList::select_item(int index) {
    if (!several()) return select_row(open_line(index));
    if (index < 0 || index >= size()) return;
    anchor = index + 1;
    select(anchor, selected(anchor));
}

void ZineList::set_style(unsigned window_style) {
    const bool frame = (style ^ window_style) & 3;
    style = window_style;
    const int focus = value();
    if (several() != takes_several()) {
        deselect();
        type(takes_several() ? FL_MULTI_BROWSER : FL_HOLD_BROWSER);
        if (focus) value(focus);
    }
    measured = widest = 0;
    redraw();
    if (kind != kView || !frame) return;
    box((style & 3) != 1 || columns.empty() || style & 0x4000 ? FL_DOWN_BOX : kReportBox); /* LVS_NOCOLUMNHEADER */
    vposition(0);
    hposition(0);
}

/* The cells of the grid. A scroll bar takes room from them. */
void ZineList::arrange() {
    if (!in_grid()) return;
    const int count = std::max(size(), 1), inner_w = w() - Fl::box_dw(box()), inner_h = h() - Fl::box_dh(box());
    while (measured < size()) {
        measured++;
        widest = std::max(widest, item_width(item_at(measured)));
    }
    cell_w = std::max(std::min(in_icons() ? std::max(picture_w, 32) + 43 : widest + 8, inner_w), 1);
    const auto rows_in = [&](int room) { return std::max(room / cell_h(), 1); };
    const auto cells_in = [&](int room) { return std::max(room / cell_w, 1); };
    if (in_columns()) {
        grid_h = rows_in(inner_h);
        if ((count + grid_h - 1) / grid_h * cell_w > inner_w) grid_h = rows_in(inner_h - scrollbar_w);
        grid_w = (count + grid_h - 1) / grid_h;
        return;
    }
    grid_w = cells_in(inner_w);
    if ((count + grid_w - 1) / grid_w * cell_h() > inner_h) grid_w = cells_in(inner_w - scrollbar_w);
    grid_h = (count + grid_w - 1) / grid_w;
}

std::vector<std::string> ZineList::label_of(int line) const {
    std::vector<std::string> lines;
    std::string rest = name_of(item_at(line));
    const size_t most = line == value() && Fl::focus() == this ? 8 : 2;
    fl_font(textfont(), textsize());
    while (!rest.empty() && lines.size() < most) {
        size_t length = 0, space = 0;
        while (length < rest.size()) {
            size_t next = length + 1;
            while (next < rest.size() && (rest[next] & 0xC0) == 0x80) next++;
            if (length && (int)fl_width(rest.c_str(), (int)next) > cell_w - 6) break;
            if (rest[length] == ' ') space = next;
            length = next;
        }
        if (length < rest.size() && space) length = space;
        if (length < rest.size() && lines.size() + 1 == most) {
            lines.push_back(fit_text(rest, cell_w - 6, textfont(), textsize()));
            break;
        }
        lines.push_back(rest.substr(0, length));
        rest.erase(0, length);
    }
    for (std::string& text : lines) text.erase(text.find_last_not_of(' ') + 1);
    return lines;
}

ZineList::Spot ZineList::spot_of(int line) const {
    const int left = column_of(line) * cell_w, top = (in_grid() ? head_of(line) - 1 : line - 1) / (in_grid() && !in_columns() ? grid_w : 1) * cell_h();
    void* const item = item_at(line);
    if (!in_icons()) {
        int from, to;
        mark_of(item, from, to);
        return {left + picture_x(line), top, left + to, top + cell_h()};
    }
    const std::vector<std::string> label = label_of(line);
    int wide = std::max(picture_w, 1);
    for (const std::string& text : label) wide = std::max(wide, (int)fl_width(text.c_str()) + 5);
    const int from = left + (cell_w - wide) / 2;
    return {from, top + 2, from + wide, top + 2 + picture_h + 4 + (int)label.size() * line_height(textfont(), textsize())};
}

/* 0 for none. A tree and a list box are hit anywhere in a row. */
int ZineList::line_at_pointer() {
    int left, top, width, height;
    bbox(left, top, width, height);
    if (!Fl::event_inside(left, top, width, height)) return 0;
    void* const item = find_item(Fl::event_y());
    if (!item || kind != kView) return item ? lineno(item) : 0;
    const int x_in = Fl::event_x() - left + hposition(), y_in = Fl::event_y() - top + vposition();
    const int line = in_grid() ? line_in(lineno(item), x_in / cell_w) : lineno(item);
    if (!line) return 0;
    const Spot spot = spot_of(line);
    return x_in >= spot.left && x_in < spot.right && y_in >= spot.top && y_in < spot.bottom ? line : 0;
}

void ZineList::show_line(int line) {
    if (!line) return;
    if (!in_grid()) return make_visible(line);
    arrange();
    int left, top, width, height;
    bbox(left, top, width, height);
    const Spot spot = spot_of(line);
    const int row = spot.top / cell_h() * cell_h(), column = column_of(line) * cell_w;
    if (row < vposition()) vposition(row);
    else if (row + cell_h() > vposition() + height) vposition(row + cell_h() - height);
    if (column < hposition()) hposition(column);
    else if (column + cell_w > hposition() + width) hposition((column + cell_w - width + cell_w - 1) / cell_w * cell_w);
}

/* Gives a list that takes several another selection, and tells of each line that changed. */
void ZineList::select_these(const std::vector<char>& wanted, int focus) {
    bool changed = focus != value();
    const int was = value();
    for (int line = 1; line <= size(); line++) {
        const bool on = wanted[(size_t)line] != 0;
        if (on == (selected(line) != 0)) continue;
        select(line, on);
        report(FLTK_EVT_ROW_SELECT, (line - 1) << 1 | on);
        changed = true;
    }
    const int kept = focus ? focus : was;
    if (kept) select(kept, selected(kept));
    redraw();
    if (changed) do_callback();
}

void ZineList::choose(int line, Choice how) {
    if (!several()) {
        if (line == value()) return;
        deselect();
        if (line) value(line);
        show_line(line);
        redraw();
        do_callback();
        return;
    }
    const int from = std::min(anchor, line), to = std::max(anchor, line);
    std::vector<char> wanted((size_t)size() + 1, 0);
    for (int i = 1; i <= size(); i++) {
        const bool old = selected(i) != 0, in = i >= from && i <= to;
        wanted[(size_t)i] = how == kOnly ? i == line : how == kToggle ? (i == line) != old : how == kRange ? in : how == kAddRange ? old || in : old;
    }
    if (line && how != kRange && how != kAddRange) anchor = line;
    show_line(line);
    select_these(wanted, line);
}

/* The pointer on a list view, or on a list box that takes several. */
int ZineList::point(int event) {
    int left, top, width, height;
    bbox(left, top, width, height);
    if (event == FL_PUSH) {
        settle = 0;
        banding = false;
        if (!Fl::event_inside(left, top, width, height)) return Fl_Hold_Browser::handle(event);
        take_focus();
        const bool ctrl = Fl::event_state(FL_CTRL) != 0, shift = Fl::event_state(FL_SHIFT) != 0, main = Fl::event_button() == FL_LEFT_MOUSE;
        const int line = line_at_pointer();
        if (!line) {
            if (kind == kView && !ctrl && !shift) choose(0, kOnly);
            banding = kind == kView && several() && main;
            band_x = Fl::event_x() - left + hposition();
            band_y = Fl::event_y() - top + vposition();
        } else if (!main) {
            if (!selected(line)) choose(line, kOnly);
        } else if (by_toggles()) {
            choose(line, kToggle);
        } else if (shift) {
            choose(line, ctrl ? kAddRange : kRange);
        } else if (ctrl) {
            choose(line, kToggle);
        } else {
            settle = kind == kView && several() && selected(line) ? line : 0;
            choose(line, settle ? kFocus : kOnly);
        }
        return 1;
    }
    if (event == FL_DRAG) {
        if (kind == kBox) {
            if (by_toggles() || Fl::event_button() != FL_LEFT_MOUSE) return 1;
            void* const item = find_item(std::max(std::min(Fl::event_y(), top + height - 1), top));
            const int last = item ? lineno(item) : 0, line = Fl::event_y() < top ? std::max(last - 1, 1) : Fl::event_y() >= top + height ? std::min(last + 1, size()) : last;
            if (line && line != value()) choose(line, kRange);
            return 1;
        }
        if (!banding) return 1;
        const int x_in = Fl::event_x() - left + hposition(), y_in = Fl::event_y() - top + vposition();
        std::vector<char> wanted((size_t)size() + 1, 0);
        for (int line = 1; line <= size(); line++) {
            const Spot spot = spot_of(line);
            wanted[(size_t)line] = spot.left <= std::max(band_x, x_in) && spot.right > std::min(band_x, x_in) && spot.top <= std::max(band_y, y_in) && spot.bottom > std::min(band_y, y_in);
        }
        select_these(wanted, value());
        return 1;
    }
    if (event != FL_RELEASE) return Fl_Hold_Browser::handle(event);
    if (settle) choose(settle, kOnly);
    if (banding) redraw();
    settle = 0;
    banding = false;
    return 1;
}

/* A key that goes to `line`, with what Shift and Ctrl make of it. */
int ZineList::go_by_key(int line) {
    const bool ctrl = Fl::event_state(FL_CTRL) != 0;
    if (!several()) choose(line, kOnly);
    else if (by_toggles()) choose(line, kFocus);
    else if (Fl::event_state(FL_SHIFT)) choose(line, ctrl ? kAddRange : kRange);
    else choose(line, ctrl ? kFocus : kOnly);
    return 1;
}

void ZineList::shape_rows(const unsigned char* shapes, int count) {
    if (count != size()) return;
    std::vector<RowShape> all((size_t)count);
    memcpy(all.data(), shapes, all.size() * sizeof(RowShape));
    if (kind != kTree) {
        for (const RowShape& shape : all) {
            if (several() && shape.open) select((int)images.size() + 1);
            images.push_back(shape.images[0]);
            if (shape.state) states.resize(images.size());
            if (shape.state) states.back() = shape.state;
        }
        return;
    }
    std::vector<std::string> names;
    std::vector<std::vector<int>> below((size_t)count + 1); /* the items under each, by its number */
    for (int i = 0; i < count; i++) {
        names.push_back(text(i + 1));
        if (all[(size_t)i].parent <= count) below[all[(size_t)i].parent].push_back(i);
    }
    remove_all();
    std::vector<std::pair<int, int>> next; /* items yet to come with their levels, the first one last */
    for (size_t i = below[0].size(); i--;) next.push_back({below[0][i], 0});
    while (!next.empty()) {
        const int item = next.back().first, level = next.back().second;
        const RowShape& shape = all[(size_t)item];
        const std::vector<int>& under = below[(size_t)item + 1];
        next.pop_back();
        branches.push_back({item, level, 0, !under.empty() || shape.parental, shape.open != 0, {shape.images[0], shape.images[1]}, shape.state});
        add(names[(size_t)item].c_str());
        for (size_t i = under.size(); i--;) next.push_back({under[i], level + 1});
    }
    unsigned more = 0;
    for (size_t i = branches.size(); i--;) {
        const unsigned bit = branches[i].level < 32 ? 1u << branches[i].level : 0;
        more &= bit | (bit - 1); /* deeper branches end here */
        branches[i].more = more;
        more |= bit;
    }
    hide_closed();
}

void ZineList::set_pictures(bool of_states, int width, int height, const unsigned char* rgba, int len) {
    std::vector<std::unique_ptr<Fl_RGB_Image>> made = pictures_of(width, height, rgba, len);
    if (of_states) return state_pictures.swap(made);
    pictures.swap(made);
    tinted.clear();
    picture_w = width;
    picture_h = height;
    for (const auto& picture : pictures) {
        if (kind != kView) break;
        tinted.emplace_back((Fl_RGB_Image*)picture->copy());
        tinted.back()->color_average(sys_sel, 0.5f);
    }
}

void ZineList::draw_state(int state, int left, int top, int height) const {
    if (!state) return;
    if (!state_pictures.empty()) {
        if ((size_t)state > state_pictures.size()) return;
        Fl_RGB_Image* const picture = state_pictures[(size_t)state - 1].get();
        picture->draw(left, top + (height - picture->h()) / 2);
        return;
    }
    /* The flat check box of lists. */
    const int side = 13, box = top + (height - side) / 2;
    fl_rectf(left + 1, box, side, side, color());
    draw_frame(left + 1, box, side, side, sys_shadow, sys_shadow);
    draw_frame(left + 2, box + 1, side - 2, side - 2, sys_face, sys_face);
    if (state == 2) draw_check_mark(left + 4, box + 3, active_r() ? sys_window_text : sys_gray_text);
}

bool ZineList::check(int event) {
    int line = value();
    if (event == FL_PUSH) {
        int left, top, width, height;
        bbox(left, top, width, height);
        void* const item = Fl::event_button() == FL_LEFT_MOUSE && Fl::event_inside(left, top, width, height) ? find_item(Fl::event_y()) : nullptr;
        line = item ? lineno(item) : 0;
        const int column = in_grid() ? (Fl::event_x() - left + hposition()) / cell_w : 0;
        if (line && in_grid()) line = line_in(line, column);
        const int from = column * cell_w + (in_icons() ? (cell_w - picture_w) / 2 - state_w : state_x(line)), into = Fl::event_x() - left + hposition() - from;
        if (into < 0 || into >= state_w) return false;
        if (in_icons() && (Fl::event_y() - top + vposition()) % cell_h() > picture_h) return false;
    } else if (event != FL_KEYBOARD || Fl::event_key() != ' ' || Fl::event_state(FL_CTRL | FL_ALT | FL_META)) {
        return false;
    }
    if (!state_at(line)) return false;
    report(FLTK_EVT_ROW_CHECK, branches.empty() ? line - 1 : branches[(size_t)line - 1].item);
    return true;
}

/* A selected item of a tree may have an image of its own; that of a list view is
   tinted. */
Fl_RGB_Image* ZineList::picture_at(int line, bool selected) const {
    const Branch* const b = branch(line);
    const int index = b ? b->images[selected && b->images[1] >= 0] : (size_t)line <= images.size() ? images[(size_t)line - 1] : -1;
    const std::vector<std::unique_ptr<Fl_RGB_Image>>& from = selected && kind == kView ? tinted : pictures;
    return index >= 0 && (size_t)index < from.size() ? from[(size_t)index].get() : nullptr;
}

/* Shows the lines whose branches are all open. */
void ZineList::hide_closed() {
    int closed = INT_MAX; /* the level of the closed branch around the line */
    for (int line = 1; line <= size(); line++) {
        const Branch& b = branches[(size_t)line - 1];
        if (b.level <= closed) closed = INT_MAX;
        if (closed == INT_MAX) show(line);
        else hide(line);
        if (closed == INT_MAX && b.parent && !b.open) closed = b.level;
    }
    measured = widest = 0;
    redraw();
}

/* For the user. A selection inside a branch that closes moves to the item that closes
   it. */
void ZineList::toggle(int line, bool open) {
    if (branches[(size_t)line - 1].open == open) return;
    branches[(size_t)line - 1].open = open;
    report(FLTK_EVT_BRANCH, branches[(size_t)line - 1].item << 1 | open);
    hide_closed();
    if (value() && !visible(value())) {
        select_row(line);
        do_callback();
    }
}

/* Opens or closes a branch, and closes those it is not in. */
void ZineList::open_alone(int line) {
    int level = branches[(size_t)line - 1].level;
    for (int other = size(); other > 0; other--) {
        const Branch& b = branches[(size_t)other - 1];
        if (other == line) continue;
        if (other < line && b.level < level) level = b.level; /* it is in this one */
        else if (b.parent && b.open) toggle(other, false);
    }
    toggle(line, !branches[(size_t)line - 1].open);
}

void ZineList::set_columns(const std::vector<Column>& all, bool whole_rows, bool grid_lines) {
    if (kind != kView) return;
    columns = all;
    full_row = whole_rows;
    ruled = grid_lines;
    if ((style & 3) == 1) box(all.empty() || style & 0x4000 ? FL_DOWN_BOX : kReportBox); /* LVS_REPORT, LVS_NOCOLUMNHEADER */
    measured = widest = 0;
    redraw();
}

int ZineList::header_at(bool& on_edge) const {
    const int across = Fl::event_x() - x() - 2 + hposition(), down = Fl::event_y() - y() - 2;
    on_edge = false;
    if (!has_header() || down < 0 || down >= list_header_h || !Fl::event_inside(this)) return -1;
    if (scrollbar.visible() && Fl::event_x() >= scrollbar.x()) return -1;
    int right = 0, found = -1;
    for (size_t i = 0; i < columns.size(); i++) {
        const int left = right;
        right += columns[i].width;
        if (across >= left && across < right) found = (int)i;
        if (across >= right - 4 && across < right + 4) {
            on_edge = true;
            return (int)i;
        }
    }
    return found;
}

/* Clicks on the header, and drags of the edges between columns. */
int ZineList::handle_header(int event) {
    bool on_edge;
    const int at = header_at(on_edge);
    if (event == FL_MOVE || event == FL_ENTER || event == FL_LEAVE) {
        window()->cursor(on_edge && event != FL_LEAVE ? FL_CURSOR_WE : FL_CURSOR_DEFAULT);
        return Fl_Hold_Browser::handle(event);
    }
    if (event == FL_PUSH) {
        if (at < 0 || Fl::event_button() != FL_LEFT_MOUSE) return point(event);
        if (!on_edge && style & 0x8000) return 1; /* LVS_NOSORTHEADER */
        held = at;
        held_in = !on_edge;
        edge_from = on_edge ? Fl::event_x() - columns[(size_t)at].width : -1;
        if (on_edge && Fl::event_clicks()) { /* as wide as the widest text */
            Column& c = columns[(size_t)at];
            fl_font(textfont(), textsize());
            double most = fl_width(c.name.c_str());
            for (int line = 1; line <= size(); line++) {
                const char* cell = text(line);
                for (int i = 0; i < at; i++) {
                    cell += strcspn(cell, "\t");
                    cell += *cell == '\t';
                }
                most = std::max(most, fl_width(cell, (int)strcspn(cell, "\t")));
            }
            c.width = (int)most + 2 * cell_side + 1 + (at ? 0 : text_x(1) - cell_side);
            edge_from = Fl::event_x() - c.width;
            report(FLTK_EVT_COLUMN_WIDTH, at << 16 | (c.width & 0xFFFF));
        }
        redraw();
        return 1;
    }
    if (held < 0 || (event != FL_DRAG && event != FL_RELEASE)) return point(event);
    if (edge_from >= 0) {
        columns[(size_t)held].width = std::min(std::max(Fl::event_x() - edge_from, 0), 0xFFFF);
        if (event == FL_RELEASE) report(FLTK_EVT_COLUMN_WIDTH, held << 16 | columns[(size_t)held].width);
    } else {
        held_in = at == held && !on_edge;
        if (event == FL_RELEASE && held_in) report(FLTK_EVT_COLUMN_CLICK, held);
    }
    if (event == FL_RELEASE) held = -1;
    redraw();
    return 1;
}

/* The line that Home, End, Page Up, Page Down or a typed letter selects, 0 for none. */
int ZineList::line_of_key() const {
    const int key = Fl::event_key(), way = key == FL_Home || key == FL_Page_Up ? -1 : 1;
    int left, top, width, height, steps = 0, to = value();
    bbox(left, top, width, height);
    const int beside = in_columns() ? grid_h : 1, below = in_grid() && !in_columns() ? grid_w : 1; /* in the grid */
    const bool arrow = key == FL_Up || key == FL_Down || (in_grid() && (key == FL_Left || key == FL_Right));
    if (arrow && kind != kTree && (in_grid() || several())) {
        if (!to) return size() ? 1 : 0;
        const int by = key == FL_Up ? -below : key == FL_Down ? below : key == FL_Left ? -beside : beside;
        return to + by >= 1 && to + by <= size() ? to + by : to;
    }
    if (in_grid() && (key == FL_Page_Up || key == FL_Page_Down)) {
        const int page = in_columns() ? grid_h * std::max(width / cell_w, 1) : grid_w * std::max(height / cell_h(), 1);
        return std::max(std::min(to + way * page, size()), std::min(size(), 1));
    }
    if (key == FL_Home || key == FL_End) steps = size();
    if (key == FL_Page_Up || key == FL_Page_Down) steps = std::max(height / row_h() - 1, 1);
    for (int line = to ? to + way : 1; steps && line >= 1 && line <= size(); line += way) {
        if (!visible(line)) continue;
        to = line;
        steps--;
    }
    if (key == FL_Home || key == FL_End || key == FL_Page_Up || key == FL_Page_Down) return to;
    for (int i = 0; i < size(); i++) {
        const int line = (value() + i) % size() + 1;
        if (visible(line) && starts_as_typed(text(line))) return line;
    }
    return 0;
}

int ZineList::handle(int event) {
    if (hold_short_bar(this, scrollbar, event) || hold_short_bar(this, hscrollbar, event)) return 1;
    int left, top, width, height;
    bbox(left, top, width, height);
    arrange();
    const bool opened = event == FL_PUSH && Fl::event_clicks() && Fl::event_button() == FL_LEFT_MOUSE &&
                        Fl::event_inside(left, top, width, height) && line_at_pointer();
    const bool on_rows = kind != kBox && (event == FL_PUSH || event == FL_RELEASE) && Fl::event_inside(left, top, width, height);
    if (on_rows && event == FL_PUSH) {
        const int line = line_at_pointer();
        int column = 0;
        if (has_columns()) for (int right = columns[0].width; column + 1 < (int)columns.size() && Fl::event_x() - left + hposition() >= right;) right += columns[(size_t)++column].width;
        report(FLTK_EVT_ROW_HIT, (line ? (branches.empty() ? line : branches[(size_t)line - 1].item + 1) : 0) << 8 | column);
    }
    if (check(event)) return Fl::focus() == this || take_focus() || 1;
    const bool clicked = on_rows && event == FL_RELEASE && Fl::event_button() == FL_LEFT_MOUSE && !banding && held < 0;
    const int taken = take(event);
    if (clicked) report(FLTK_EVT_CLICK, 0);
    if (opened) report(FLTK_EVT_ROW_OPEN, 0);
    return taken;
}

/* The parent hears of the keys in a list view or a tree before that moves the selection. A
   dialog has a use of its own for some. */
void ZineList::tell_key(int event) {
    const int key = Fl::event_key();
    if (kind == kBox || !ctrl_id_of(this) || Fl::event_state(FL_ALT | FL_META)) return;
    if (event == FL_KEYUP) return emit_key(fltk_key_to_vk(key), false);
    const bool moves = key == FL_Tab || key == FL_Enter || key == FL_KP_Enter || key == FL_Escape || (key >= FL_Left && key <= FL_Down);
    if (event != FL_KEYBOARD || key == FL_Tab || (window() != g_window && moves)) return;
    emit_key(fltk_key_to_vk(key), true);
    g_key_sent = true;
}

int ZineList::take(int event) {
    tell_key(event);
    if (has_header() && event != FL_KEYBOARD) return handle_header(event);
    if ((kind == kView || several()) && (event == FL_PUSH || event == FL_DRAG || event == FL_RELEASE)) return point(event);
    if (several() && event == FL_KEYBOARD && (Fl::event_key() == FL_Enter || Fl::event_key() == FL_KP_Enter)) return 0; /* FLTK would take it */
    if (several() && event == FL_KEYBOARD && Fl::event_key() == ' ' && value()) {
        choose(value(), by_toggles() || Fl::event_state(FL_CTRL) ? kToggle : kOnly);
        return 1;
    }
    if (const int line = event == FL_KEYBOARD ? line_of_key() : 0) {
        if (several() || in_grid()) return go_by_key(line);
        if (line == value()) return 1;
        select_row(line);
        do_callback();
        return 1;
    }
    if (branches.empty() || !(event == FL_PUSH || event == FL_KEYBOARD)) return Fl_Hold_Browser::handle(event);
    if (event == FL_PUSH) {
        void* item = find_item(Fl::event_y());
        const int line = item ? lineno(item) : 0;
        const Branch* b = branch(line);
        if (!b || !b->parent || !Fl::event_inside(this)) return Fl_Hold_Browser::handle(event);
        int left, top, width, height;
        bbox(left, top, width, height);
        const int in_branch = Fl::event_x() - left + hposition() - branch_x(b->level);
        const bool on_box = (style & kButtons) && in_branch >= 0 && in_branch < tree_branch_w;
        if (on_box) toggle(line, !b->open);
        if (on_box) return 1;
        const int done = Fl_Hold_Browser::handle(event);
        if (style & 0x400 && Fl::event_button() == FL_LEFT_MOUSE) open_alone(line); /* TVS_SINGLEEXPAND */
        else if (Fl::event_clicks()) toggle(line, !branch(line)->open);
        return done;
    }
    const Branch* b = branch(value());
    if (!b || (Fl::event_key() != FL_Left && Fl::event_key() != FL_Right)) return Fl_Hold_Browser::handle(event);
    /* Left closes the branch, then goes to its parent; Right opens it, then goes in. */
    const bool right = Fl::event_key() == FL_Right;
    if (b->parent && b->open != right) {
        toggle(value(), right);
        return 1;
    }
    int to = value() + (right && b->parent);
    if (!right) while (to > 1 && branches[(size_t)to - 1].level >= b->level) to--;
    if (to == value() || (!right && branches[(size_t)to - 1].level >= b->level)) return 1;
    select_row(to);
    do_callback();
    return 1;
}

/* Every second pixel of a line. */
static void draw_dots(int x, int y, int dx, int dy, int length) {
    fl_color(sys_shadow);
    for (int i = 0; i < length; i += 2) fl_rectf(x + i * dx, y + i * dy, 1, 1);
}

/* The header of the columns, over the part of the frame above the rows. */
void ZineList::draw_header(int left, int width) const {
    const int top = y() + 2;
    fl_push_clip(left, top, width, list_header_h);
    int at = left - hposition();
    for (size_t i = 0; i < columns.size(); i++) {
        const Column& c = columns[i];
        draw_header_cell(c.name, at, top, c.width, list_header_h, c.align, (int)i == held && held_in);
        at += c.width;
    }
    /* Past the last column it goes on, without an end. */
    draw_header_cell("", at, top, std::max(left + width - at, 0) + 2, list_header_h, FL_ALIGN_LEFT, false);
    fl_pop_clip();
}

void ZineList::draw_cells(void* item, int left, int top, int height, bool marked) const {
    const char* cell = item_text(item);
    for (size_t i = 0; i < columns.size(); i++) {
        const Column& c = columns[i];
        const size_t length = strcspn(cell, "\t");
        const int side = i ? cell_side : text_x(lineno(item)), text_w = c.width - side - cell_side;
        if (text_w > 0) {
            draw_text(fit_text(std::string(cell, length), text_w, textfont(), textsize()).c_str(), left + side, top, text_w, height, c.align,
                      ink(marked && (full_row || !i)), true, textfont(), textsize());
        }
        cell += length + (cell[length] == '\t');
        left += c.width;
    }
}

/* An item of LVS_ICON: the picture over its name. */
void ZineList::draw_icon(int line, int left, int top) const {
    const bool marked = selected(line) != 0, always = (style & 8) != 0, lit = marked && shows_selection(); /* LVS_SHOWSELALWAYS */
    const std::vector<std::string> label = label_of(line);
    const int text_h = line_height(textfont(), textsize()), at = left + (cell_w - picture_w) / 2;
    if (state_at(line)) draw_state(state_at(line), at - state_w, top + 2, picture_h);
    if (Fl_RGB_Image* const image = picture_at(line, lit)) image->draw(at, top + 2);
    int wide = 0, line_top = top + 2 + picture_h + 4;
    for (const std::string& text : label) wide = std::max(wide, (int)fl_width(text.c_str()) + 5);
    const int from = left + (cell_w - wide) / 2, high = (int)label.size() * text_h;
    const bool focused = Fl::focus() == this && line == value();
    if (lit || (marked && always)) fl_rectf(from, line_top, wide, high, lit ? selection_color() : sys_face);
    else if (focused) fl_rectf(from, line_top, wide, high, color()); /* longer, over what is below */
    if (focused) draw_focus_dots(from, line_top, wide, high, lit ? sys_sel_focus : sys_text);
    for (const std::string& text : label) {
        draw_text(text.c_str(), from, line_top, wide, text_h, FL_ALIGN_CENTER, ink(lit), true, textfont(), textsize());
        line_top += text_h;
    }
}

void ZineList::item_draw(void* item, int left, int top, int width, int height) const {
    if (!in_grid()) return draw_line(item, left, top, width, height);
    fl_rectf(left, top, width, height, color());
    const int head = lineno(item);
    for (int column = 0; column < grid_w; column++) {
        const int line = line_in(head, column), cell = left + column * cell_w;
        if (!line) break;
        if (in_icons()) draw_icon(line, cell, top);
        else draw_line(item_at(line), cell, top, cell_w, height);
    }
}

void ZineList::draw_line(void* item, int left, int top, int width, int height) const {
    const int line = lineno(item);
    /* Without the focus the selection is gray, or hidden. */
    const bool always = (style & (kind == kTree ? 0x20u : 8u)) != 0; /* TVS_SHOWSELALWAYS, LVS_SHOWSELALWAYS */
    const bool selected = item_selected(item) && shows_selection();
    if (kind == kBox) {
        if (selected) fl_rectf(left, top, width, height, selection_color()); /* FLTK pales it when disabled */
    } else {
        /* Only the name is selected; FLTK has filled the row. */
        int from, to;
        fl_rectf(left, top, width, height, color());
        mark_of(item, from, to);
        if (item_selected(item) && (selected || always)) fl_rectf(left + from, top, to - from, height, selected ? selection_color() : sys_face);
    }
    if (state_at(line)) {
        fl_push_clip(left, top, has_columns() ? columns[0].width : width, height);
        draw_state(state_at(line), left + state_x(line), top, height);
        fl_pop_clip();
    }
    if (Fl_RGB_Image* image = picture_at(line, kind == kTree ? item_selected(item) != 0 : selected)) {
        const int from = picture_x(line);
        fl_push_clip(left + from, top, has_columns() ? std::max(std::min(picture_w, columns[0].width - from), 0) : picture_w, height);
        image->draw(left + from, top + (height - picture_h) / 2);
        fl_pop_clip();
    }
    if (has_columns()) return draw_cells(item, left, top, height, selected);
    if (kind == kTree) {
        const Branch only = {line - 1, 0, line < size() ? 1u : 0u, false, false, {-1, -1}, 0};
        const Branch* b = branch(line) ? branch(line) : &only;
        const int middle = height / 2;
        for (int level = 0; level <= b->level && level < 32 && (style & kLines); level++) {
            const int x = left + branch_x(level) + 9;
            const bool below = (b->more >> level & 1) != 0;
            if (x < left) continue;
            if (level == b->level) {
                const int from = line == 1 ? middle : 0;
                draw_dots(x, top + from, 0, 1, (below ? height : middle + 1) - from);
                draw_dots(x + 2, top + middle, 1, 0, 8);
            } else if (below) {
                draw_dots(x, top, 0, 1, height);
            }
        }
        const int box = left + branch_x(b->level) + 5;
        if (b->parent && (style & kButtons) && box >= left) {
            fl_rectf(box, top + middle - 4, 9, 9, sys_window);
            draw_frame(box, top + middle - 4, 9, 9, sys_shadow, sys_shadow);
            fl_rectf(box + 2, top + middle, 5, 1, sys_window_text);
            if (!b->open) fl_rectf(box + 4, top + middle - 2, 1, 5, sys_window_text);
        }
    }
    const std::string name = name_of(item);
    draw_text((in_grid() ? fit_text(name, width - text_x(line) - 2, textfont(), textsize()) : name).c_str(), left + text_x(line), top, width - text_x(line), height,
              FL_ALIGN_LEFT, ink(selected), true, textfont(), textsize());
}

void ZineList::draw() {
    if (kind == kView) color(active_r() ? sys_window : sys_face);
    arrange();
    if (!in_icons()) vposition((vposition() + row_h() - 1) / row_h() * row_h()); /* the top row is whole */
    if (in_columns()) hposition((hposition() + cell_w - 1) / cell_w * cell_w);
    Fl_Hold_Browser::draw();
    if (in_icons()) scrollbar.linesize(cell_h() / 3);
    if (in_columns()) hscrollbar.linesize(cell_w);
    if (ruled && has_columns()) draw_rules();
    draw_focus_row();
    if (banding && Fl::pushed() == this) {
        int left, top, width, height;
        bbox(left, top, width, height);
        const int from_x = left - hposition() + band_x, from_y = top - vposition() + band_y;
        fl_push_clip(left, top, width, height);
        draw_focus_dots(std::min(from_x, Fl::event_x()), std::min(from_y, Fl::event_y()), std::abs(Fl::event_x() - from_x) + 1, std::abs(Fl::event_y() - from_y) + 1);
        fl_pop_clip();
    }
    if (has_header()) {
        int left, top, width, height;
        bbox(left, top, width, height);
        draw_header(left, width);
        if (scrollbar.visible()) { /* it stands beside the header too */
            scrollbar.resize(scrollbar.x(), y() + 2, scrollbar.w(), height + list_header_h);
            scrollbar.redraw();
            draw_child(scrollbar);
        }
    }
    draw_scroll_arrows(scrollbar);
    draw_scroll_arrows(hscrollbar);
}

/* LVS_EX_GRIDLINES */
void ZineList::draw_rules() const {
    int left, top, width, height;
    bbox(left, top, width, height);
    fl_push_clip(left, top, width, height);
    for (int y = top + row_h() - 1; y < top + height; y += row_h()) fl_rectf(left, y, width, 1, sys_face);
    int right = left - hposition() - 1;
    for (const Column& c : columns) fl_rectf(right += c.width, top, 1, height, sys_face);
    fl_pop_clip();
}

/* The focus is dotted on the row, over the lines FLTK drew around it. */
void ZineList::draw_focus_row() const {
    if (Fl::focus() != this || !value()) return;
    const int head = in_grid() ? head_of(value()) : value();
    void* const item = item_at(value());
    int left, top, width, height;
    bbox(left, top, width, height);
    fl_push_clip(left, top, width, height);
    int line = top - vposition();
    if (in_grid()) line += (in_columns() ? head - 1 : (head - 1) / grid_w) * cell_h();
    else for (int above = 1; above < value(); above++) line += visible(above) ? row_h() : 0;
    const Fl_Color dots = item_selected(item) ? sys_sel_focus : sys_text;
    if (kind == kBox) fl_rectf(left, line, width, row_h(), item_selected(item) ? selection_color() : color());
    item_draw(item_at(head), left - hposition(), line, width + hposition(), cell_h());
    if (kind == kBox) {
        draw_focus_dots(left, line, width, row_h(), dots);
    } else if (!in_icons()) {
        int from, to;
        mark_of(item, from, to);
        draw_focus_dots(left - hposition() + column_of(value()) * cell_w + from, line, to - from, row_h(), dots);
    }
    fl_pop_clip();
}

/* A tab control. The selected tab is 2px larger on every side, covers its neighbors and
   opens into the page. The guest places the tabs. One row that is wider than the control
   has arrows to scroll it. */
class ZineTabs : public Fl_Widget {
public:
    struct Tab {
        std::string text;
        int left, top, width, image;
    };
    std::vector<Tab> tabs;
    std::vector<std::unique_ptr<Fl_RGB_Image>> pictures;
    int tab_h = 0, strip_h = 0; /* 0 for buttons, which have no page */
    int chosen = -1;

    ZineTabs(int x, int y, int w, int h, unsigned window_style) : Fl_Widget(x, y, w, h), style(window_style) { era_text(this); }
    ~ZineTabs() override;
    int handle(int event) override;
    void choose(int tab) {
        chosen = tab;
        reveal();
        redraw();
    }

protected:
    void draw() override;

private:
    const unsigned style;
    int first = 0, held = -1; /* the tab at the left, and the arrow that is down */
    static const int arrows_w = 32;
    int width() const { return tabs.empty() ? 0 : tabs.back().left + tabs.back().width; }
    bool scrolls() const { return !(style & 0x200) && width() > w() - 2; } /* TCS_MULTILINE */
    int left_of(int tab) const { return x() + tabs[(size_t)tab].left - (scrolls() ? tabs[(size_t)first].left - 2 : 0); }
    int right() const { return x() + w() - (scrolls() ? arrows_w + 2 : 0); }
    bool more() const { return left_of((int)tabs.size() - 1) + tabs.back().width > right(); }
    void reveal();
    int tab_at_pointer() const;
    int arrow_at_pointer() const;
    void scroll(int arrow) {
        if (arrow ? more() : first > 0) first += arrow ? 1 : -1;
        redraw();
    }
    void user_chooses(int tab) {
        if (tab == chosen || tab < 0 || tab >= (int)tabs.size()) return;
        choose(tab);
        do_callback();
    }
    void draw_tab(int tab) const;
    void draw_content(const Tab& tab, int left, int top, int width, int height) const;
    static void repeat_cb(void* self) {
        ZineTabs* const strip = (ZineTabs*)self;
        if (strip->arrow_at_pointer() == strip->held) strip->scroll(strip->held);
        Fl::repeat_timeout(0.15, repeat_cb, self);
    }
};
ZineTabs::~ZineTabs() { Fl::remove_timeout(repeat_cb, this); }

/* Scrolls until the chosen tab shows. */
void ZineTabs::reveal() {
    first = std::max(std::min(first, (int)tabs.size() - 1), 0);
    if (!scrolls()) first = 0;
    if (chosen < 0 || first == chosen) return;
    if (chosen < first) first = chosen;
    while (first < chosen && left_of(chosen) + tabs[(size_t)chosen].width > right()) first++;
}

int ZineTabs::tab_at_pointer() const {
    for (int i = first; i < (int)tabs.size(); i++) {
        if (Fl::event_x() < right() && Fl::event_inside(left_of(i), y() + tabs[(size_t)i].top, tabs[(size_t)i].width, tab_h)) return i;
    }
    return -1;
}

int ZineTabs::arrow_at_pointer() const {
    if (!scrolls() || !Fl::event_inside(x() + w() - arrows_w, y() + 2, arrows_w, arrows_w / 2)) return -1;
    return Fl::event_x() >= x() + w() - arrows_w / 2;
}

int ZineTabs::handle(int event) {
    switch (event) {
        case FL_FOCUS: case FL_UNFOCUS: redraw(); return 1;
        case FL_PUSH: {
            if (Fl::event_button() != FL_LEFT_MOUSE) return 0;
            held = arrow_at_pointer();
            if (held >= 0) {
                scroll(held);
                Fl::add_timeout(0.4, repeat_cb, this);
                return 1;
            }
            const int tab = tab_at_pointer();
            if (tab < 0) return 0;
            if (tab == chosen && !(style & 0x8000)) take_focus(); /* TCS_FOCUSNEVER; the first click only chooses */
            user_chooses(tab);
            return 1;
        }
        case FL_DRAG: if (held >= 0) redraw(); return 1;
        case FL_RELEASE:
            Fl::remove_timeout(repeat_cb, this);
            held = -1;
            redraw();
            return 1;
        case FL_KEYBOARD:
            switch (Fl::event_key()) {
                case FL_Left: user_chooses(chosen - 1); return 1;
                case FL_Right: user_chooses(chosen + 1); return 1;
                case FL_Home: user_chooses(0); return 1;
                case FL_End: user_chooses((int)tabs.size() - 1); return 1;
                default: return 0;
            }
        default: return Fl_Widget::handle(event);
    }
}

/* The picture and the text side by side in the middle. */
void ZineTabs::draw_content(const Tab& tab, int left, int top, int width, int height) const {
    const Fl_RGB_Image* const from = tab.image >= 0 && (size_t)tab.image < pictures.size() ? pictures[(size_t)tab.image].get() : nullptr;
    fl_font(labelfont(), labelsize());
    const int picture_w = from ? from->w() + (tab.text.empty() ? 0 : 3) : 0, text_w = (int)std::ceil(fl_width(tab.text.c_str()));
    const int start = left + std::max(width - picture_w - text_w, 0) / 2;
    fl_push_clip(left, top, width, height);
    if (from) ((Fl_RGB_Image*)pictures[(size_t)tab.image].get())->draw(start, top + (height - from->h() + 1) / 2);
    fl_pop_clip();
    draw_text(tab.text.c_str(), start + picture_w, top + (height - line_h + 1) / 2, left + width - start - picture_w, line_h, FL_ALIGN_LEFT, sys_text, active_r() != 0);
}

void ZineTabs::draw_tab(int i) const {
    const Tab& tab = tabs[(size_t)i];
    const bool selected = i == chosen, dotted = selected && Fl::focus() == this;
    int l = left_of(i), t = y() + tab.top, width = tab.width, high = tab_h;
    if (!strip_h) { /* TCS_BUTTONS */
        fl_rectf(l, t, width, high, sys_face);
        if (selected) edge_well(l, t, width, high);
        else edge_button(l, t, width, high);
        draw_content(tab, l + 2 + selected, t + 2 + selected, width - 4, high - 4);
        if (dotted) draw_focus_dots(l + 3, t + 3, width - 6, high - 6);
        return;
    }
    if (selected) {
        l -= 2;
        t -= 2;
        width += 4;
        high += 3; /* over the edge of the page */
    }
    fl_rectf(l + 1, t + 1, width - 3, high - 1, sys_face);
    fl_rectf(l, t + 2, 1, high - 2, sys_hilight);
    fl_rectf(l + 1, t + 1, 1, 1, sys_hilight);
    fl_rectf(l + 2, t, width - 4, 1, sys_hilight);
    fl_rectf(l + width - 2, t + 1, 1, 1, sys_dk_shadow);
    fl_rectf(l + width - 2, t + 2, 1, high - 2, sys_shadow);
    fl_rectf(l + width - 1, t + 2, 1, high - 2, sys_dk_shadow);
    draw_content(tab, l + 2, t + 1, width - 4, tab_h - 1);
    if (dotted) draw_focus_dots(l + 4, t + 4, width - 8, high - 8);
}

void ZineTabs::draw() {
    fl_push_clip(x(), y(), w(), h());
    fl_rectf(x(), y(), w(), h(), sys_face);
    if (strip_h) edge_button(x(), y() + strip_h, w(), h() - strip_h);
    else if (tabs.empty()) edge_button(x(), y(), w(), h());
    fl_push_clip(x(), y(), right() - x() + (scrolls() ? 0 : 2), h());
    for (int i = first; i < (int)tabs.size(); i++) if (i != chosen) draw_tab(i);
    if (chosen >= first && chosen < (int)tabs.size()) draw_tab(chosen);
    fl_pop_clip();
    if (scrolls()) {
        const int left = x() + w() - arrows_w, side = arrows_w / 2, down = held >= 0 && arrow_at_pointer() == held ? held : -1;
        draw_arrow_button(left, y() + 2, side, side, kLeft, 4, down == 0, first > 0);
        draw_arrow_button(left + side, y() + 2, side, side, kRight, 4, down == 1, more());
    }
    fl_pop_clip();
    redraw_above(this);
}

/* A box that scrolls. */
class ZineScroll : public Fl_Scroll {
public:
    ZineScroll(int x, int y, int w, int h) : Fl_Scroll(x, y, w, h) {
        box(FL_FLAT_BOX);
        era_scrollbar(scrollbar);
        era_scrollbar(hscrollbar);
    }
    ~ZineScroll() override;

protected:
    void draw() override;
};
ZineScroll::~ZineScroll() = default;
void ZineScroll::draw() {
    Fl_Scroll::draw();
    draw_scroll_arrows(scrollbar);
    draw_scroll_arrows(hscrollbar);
}

static void fill_focused(int x, int y, int w, int h) {
    fl_rectf(x, y, w, h, sys_sel);
    draw_focus_dots(x, y, w, h, sys_sel_focus);
}

static const int place_indent = 10; /* of a folder below another one */

/* What the user does with a combo box of the guest: ComboAct of renderer.zig. */
enum ComboAct { kListOpens, kListCancelled, kListChosen, kEditEntered, kEditEscaped };
static void tell_combo(const Fl_Widget* box, ComboAct act);

/* A box with one of the entries, and a list of them to open under it. */
class ZineChoice : public Fl_Widget {
public:
    struct Entry {
        std::string text;
        int icon, level; /* of a folder, for ZineLookIn, or of `pictures` */
        int chosen_icon = -1; /* while it is the chosen one */
        explicit Entry(const std::string& name, int picture = -1, int depth = 0) : text(name), icon(picture), level(depth) {}
    };
    int list_h = 0; /* as the guest gave it, 0 for none */
    std::vector<std::unique_ptr<Fl_RGB_Image>> pictures, tinted; /* the second of a marked entry */

    ZineChoice(int x, int y, int w, int h) : Fl_Widget(x, y, w, h) {
        box(FL_DOWN_BOX);
        color(sys_window);
        era_text(this);
    }
    ~ZineChoice() override;
    int handle(int event) override;
    /* Takes the entries, once an open list has closed. None is chosen. */
    void take(std::vector<Entry> from);
    int count() const { return (int)entries.size(); }
    int value() const { return chosen; }
    void value(int entry) { chosen = entry >= 0 && entry < count() ? entry : -1; redraw(); }
    const char* text() const { return chosen < 0 ? "" : entries[(size_t)chosen].text.c_str(); }
    /* Chooses the entry that reads `text`. */
    void select(const char* text);
    /* As the user does, with the callback. */
    void pick(int entry);
    /* Opens the list, and returns once it has closed. */
    void drop();
    /* The entry that a key goes to from `from`, -1 for none. */
    int entry_of_key(int from, int page) const;
    virtual int entry_h() const {
        const int text_h = line_height(labelfont(), labelsize());
        return pictures.empty() ? text_h : std::max(text_h, pictures[0]->h() + 1);
    }
    void set_pictures(int width, int height, const unsigned char* rgba, int len);
    /* How far a picture moves the text beside it. */
    int picture_room() const { return pictures.empty() ? 0 : pictures[0]->w() + 4; }
    void draw_picture(int picture, bool marked, int left, int top, int height) const;
    int picture_of_chosen() const { return chosen < 0 ? -1 : entries[(size_t)chosen].chosen_icon; }
    virtual void draw_row(int entry, int x, int y, int w, int h, bool marked) const;

protected:
    void draw() override;
    /* A picture and the text beside it, which alone is marked. */
    void draw_pictured(const Entry& entry, int picture, int x, int y, int w, int h, bool marked) const;
    /* The chosen entry in the closed box, in white on blue with the focus. */
    virtual void draw_chosen(int x, int y, int w, int h, bool focused) const;
    std::vector<Entry> entries;

private:
    std::vector<Entry> later;
    bool dropped = false, changed = false;
    int chosen = -1;
};
ZineChoice::~ZineChoice() = default;

void ZineChoice::take(std::vector<Entry> from) {
    later.swap(from);
    changed = dropped;
    if (dropped) return;
    entries.swap(later);
    later.clear();
    value(-1);
}
void ZineChoice::select(const char* text) {
    for (int i = 0; i < count(); i++) {
        if (strcasecmp(entries[(size_t)i].text.c_str(), text) == 0) return value(i);
    }
}
void ZineChoice::pick(int entry) {
    if (entry == chosen) return;
    value(entry);
    do_callback();
}
void ZineChoice::draw() {
    draw_box();
    const bool focused = Fl::focus() == this && !dropped;
    draw_chosen(x() + 3, y() + 3, w() - scrollbar_w - 6, h() - 6, focused);
    draw_arrow_button(x() + w() - scrollbar_w - 2, y() + 2, scrollbar_w, h() - 4, kDown, 4, dropped, active_r() != 0);
}
void ZineChoice::set_pictures(int width, int height, const unsigned char* rgba, int len) {
    std::vector<std::unique_ptr<Fl_RGB_Image>> made = pictures_of(width, height, rgba, len);
    pictures.swap(made);
    tinted.clear();
    for (const auto& picture : pictures) {
        tinted.emplace_back((Fl_RGB_Image*)picture->copy());
        tinted.back()->color_average(sys_sel, 0.5f);
    }
    redraw();
}
void ZineChoice::draw_picture(int picture, bool marked, int left, int top, int height) const {
    if (picture < 0 || (size_t)picture >= pictures.size()) return;
    Fl_RGB_Image* const image = (marked ? tinted : pictures)[(size_t)picture].get();
    image->draw(left, top + (height - image->h()) / 2);
}
void ZineChoice::draw_pictured(const Entry& entry, int picture, int x, int y, int w, int h, bool marked) const {
    const int room = picture_room();
    draw_picture(picture, marked, x, y, h);
    fl_font(labelfont(), labelsize());
    const int text_w = std::min((int)std::ceil(fl_width(entry.text.c_str())) + 4, w - room);
    if (marked) fill_focused(x + room - 2, y, text_w, h);
    draw_text(entry.text.c_str(), x + room, y, w - room, h, FL_ALIGN_LEFT, marked ? sys_sel_text : sys_window_text, active_r() != 0, labelfont(), labelsize());
}
void ZineChoice::draw_chosen(int x, int y, int w, int h, bool focused) const {
    if (!pictures.empty()) {
        if (chosen >= 0) draw_pictured(entries[(size_t)chosen], picture_of_chosen(), x, y, w, h, focused);
        return;
    }
    if (focused) fill_focused(x, y, w, h);
    draw_text(text(), x + 1, y, w - 2, h, FL_ALIGN_LEFT, focused ? sys_sel_text : sys_window_text, active_r() != 0, labelfont(), labelsize());
}
void ZineChoice::draw_row(int entry, int x, int y, int w, int h, bool marked) const {
    const Entry& row = entries[(size_t)entry];
    if (!pictures.empty()) {
        const int indent = 3 + std::min(row.level * place_indent, w / 2);
        return draw_pictured(row, entry == chosen ? row.chosen_icon : row.icon, x + indent, y, w - indent, h, marked);
    }
    if (marked) fl_rectf(x, y, w, h, sys_sel);
    draw_text(row.text.c_str(), x + 3, y, w - 3, h, FL_ALIGN_LEFT, marked ? sys_sel_text : sys_window_text, true, labelfont(), labelsize());
}
int ZineChoice::entry_of_key(int from, int page) const {
    const int last = count() - 1;
    switch (Fl::event_key()) {
        case FL_Up: case FL_Left: return std::max(from - 1, 0);
        case FL_Down: case FL_Right: return std::min(from + 1, last);
        case FL_Home: return 0;
        case FL_End: return last;
        case FL_Page_Up: return std::max(from - page, 0);
        case FL_Page_Down: return std::min(from + page, last);
        default: break;
    }
    for (int i = 1; i <= last + 1; i++) {
        const int entry = (from + i) % (last + 1);
        if (starts_as_typed(entries[(size_t)entry].text.c_str())) return entry;
    }
    return -1;
}
int ZineChoice::handle(int event) {
    switch (event) {
        case FL_ENTER:
        case FL_LEAVE: return 1;
        case FL_FOCUS:
        case FL_UNFOCUS: redraw(); return 1;
        case FL_PUSH:
            if (Fl::event_button() != FL_LEFT_MOUSE) return 1;
            take_focus();
            drop();
            return 1;
        case FL_KEYBOARD: {
            const int key = Fl::event_key();
            if (key == FL_F + 4 || (Fl::event_state(FL_ALT) && (key == FL_Up || key == FL_Down))) {
                drop();
                return 1;
            }
            const int entry = entry_of_key(chosen, count());
            if (entry >= 0) pick(entry);
            return entry >= 0;
        }
        default: return Fl_Widget::handle(event);
    }
}

/* The window of an open list. */
class ZineDropList : public ZinePopup {
public:
    int marked;

    explicit ZineDropList(const ZineChoice& of);
    ~ZineDropList() override;
    int page() const { return (h() - 2) / row_h; }
    int row_at(int x, int y) const {
        const int row = top + (y - 1) / row_h;
        return x < 1 || x >= 1 + rows_w() || y < 1 || y >= h() - 1 || row >= choice.count() ? -1 : row;
    }
    void mark(int row) { if (row != marked) { marked = row; redraw(); } }
    void scroll_to(int row) {
        top = std::max(0, std::min(row, choice.count() - page()));
        bar.value(top, page(), 0, choice.count());
        redraw();
    }
    void scroll(int by) { scroll_to(top + by); }
    void reveal(int row) { scroll_to(std::max(std::min(top, row), row - page() + 1)); }
    /* The pointer at (x, y) for the scroll bar, which keeps it while a button is down. */
    bool scrolls(int event, int x, int y);

protected:
    void draw() override;

private:
    const ZineChoice& choice;
    const int row_h;
    int top = 0;
    Fl_Scrollbar bar;
    int rows_w() const { return w() - 2 - (bar.visible() ? scrollbar_w : 0); }
};
ZineDropList::~ZineDropList() = default;

ZineDropList::ZineDropList(const ZineChoice& of)
    : marked(of.value()), choice(of), row_h(of.entry_h()), bar(0, 0, scrollbar_w, 1) {
    /* A guest that gives no height for the list, or too little, gets this many rows. */
    const int most = of.list_h > 2 + 2 * row_h ? (of.list_h - 2) / row_h : 12, rows = std::min(of.count(), most);
    size(of.w(), rows * row_h + 2);
    era_scrollbar(bar);
    bar.resize(w() - 1 - scrollbar_w, 1, scrollbar_w, h() - 2);
    bar.callback([](Fl_Widget* moved, void*) { ((ZineDropList*)moved->parent())->scroll_to(((Fl_Scrollbar*)moved)->value()); });
    if (rows == of.count()) bar.hide();
    add(bar);
    reveal(std::max(marked, 0));
}

void ZineDropList::draw() {
    fl_rectf(0, 0, w(), h(), sys_window);
    edge_line(0, 0, w(), h());
    for (int row = top; row < std::min(top + page(), choice.count()); row++) {
        choice.draw_row(row, 1, 1 + (row - top) * row_h, rows_w(), row_h, row == marked);
    }
    if (!bar.visible()) return;
    draw_child(bar);
    draw_scroll_arrows(bar);
}

bool ZineDropList::scrolls(int event, int x, int y) {
    const bool holds = Fl::pushed() == &bar;
    Fl::e_x = x;
    Fl::e_y = y;
    if (!holds && !(event == FL_PUSH && bar.visible() && Fl::event_inside(&bar))) return false;
    if (event == FL_PUSH) {
        note_press();
        Fl::pushed(&bar);
    }
    if (event == FL_RELEASE) Fl::pushed(nullptr);
    bar.handle(event == FL_MOVE ? FL_DRAG : event);
    bar.redraw();
    return true;
}

class ListRun : public Popups {
public:
    explicit ListRun(ZineChoice& of) : choice(of) {}
    ~ListRun() override;
    /* The entry the user chose, -1 for none. */
    int run();

protected:
    bool point(int event, int window, int x, int y) override;
    void type() override;

private:
    ZineChoice& choice;
    int picked = -1;
    bool closing = false; /* the box was pressed again */
    ZineDropList& list() const { return *(ZineDropList*)windows[0].get(); }
};
ListRun::~ListRun() = default;

int ListRun::run() {
    begin(choice.window());
    windows.emplace_back(new ZineDropList(choice));
    list().open(owner, choice.x(), choice.y() + choice.h(), choice.x(), choice.y() - list().h());
    wait();
    return picked;
}

bool ListRun::point(int event, int window, int x, int y) {
    if (window != kElsewhere && list().scrolls(event, pointer_x(0), pointer_y(0))) return true;
    if (window == 0) {
        const int row = list().row_at(x, y);
        if (event == FL_MOUSEWHEEL) list().scroll(3 * Fl::event_dy());
        if (row >= 0) list().mark(row);
        if (event != FL_RELEASE || !chooses() || row < 0) return true;
        picked = row;
        close();
        return true;
    }
    const bool on_box = window == kOwner && x >= choice.x() && x < choice.x() + choice.w() && y >= choice.y() && y < choice.y() + choice.h();
    if (event == FL_PUSH && !on_box) return false;
    if (event == FL_PUSH) closing = true;
    if (event == FL_RELEASE && closing) close();
    return true;
}

void ListRun::type() {
    const int key = Fl::event_key();
    if (key == FL_Escape) return close();
    if (key == FL_Enter || key == FL_KP_Enter || key == FL_Tab || key == FL_F + 4 || (Fl::event_state(FL_ALT) && (key == FL_Up || key == FL_Down))) {
        picked = list().marked;
        return close();
    }
    const int row = choice.entry_of_key(list().marked, list().page());
    if (row < 0) return;
    list().mark(row);
    list().reveal(row);
}

void ZineChoice::drop() {
    Fl_Widget_Tracker self(this);
    tell_combo(this, kListOpens); /* the guest may fill it now */
    if (self.deleted()) return;
    int picked = -1;
    if (!entries.empty()) {
        const OpenMenu open(this);
        dropped = true;
        redraw();
        picked = ListRun(*this).run();
        dropped = false;
        redraw();
    }
    if (self.deleted()) return;
    if (picked >= 0) pick(picked);
    if (self.deleted()) return;
    tell_combo(this, picked >= 0 ? kListChosen : kListCancelled);
    if (changed) take(std::vector<Entry>(later));
}

/* A combo box with a field to type in: CBS_DROPDOWN, or CBS_SIMPLE, whose list
   stays open under it. The callback reports an entry the user chose. */
class ZineCombo : public Fl_Group {
public:
    ZineField* field;
    ZineChoice* choice = nullptr; /* the arrow and the entries, or */
    ZineList* list = nullptr;     /* the open list */
    bool tells_end = false;       /* of the typing: Enter and Escape are for the guest */
    int picture = -1;             /* beside the text */

    ZineCombo(int x, int y, int w, int h, bool simple);
    ~ZineCombo() override;
    int handle(int event) override;
    void resize(int x, int y, int w, int h) override;
    int index() const { return choice ? choice->value() : list->selected_item(); }
    /* Selects an entry, -1 for none, and puts its text in the field. */
    void select(int index);
    void paint(Fl_Color c, Fl_Color text);

protected:
    void draw() override;

private:
    class Field : public ZineField {
    public:
        Field(Fl_Boxtype edge) : ZineField(0, 0, 0, 0, edge) {}
        ~Field() override;
        int handle(int event) override;
    };
    /* The entry before or after the current one, by the user. */
    void step(int by);
};
ZineCombo::~ZineCombo() = default;
ZineCombo::Field::~Field() = default;
ZineCombo::ZineCombo(int x, int y, int w, int h, bool simple) : Fl_Group(x, y, w, h) {
    if (simple) list = new ZineList(x, y, w, h);
    else choice = new ZineChoice(x, y, w, h);
    Fl_Widget* const entries = simple ? (Fl_Widget*)list : choice;
    entries->clear_visible_focus();
    entries->callback([](Fl_Widget* chosen, void*) {
        ZineCombo* combo = (ZineCombo*)chosen->parent();
        combo->select(combo->index());
        combo->do_callback();
    });
    field = new Field(simple ? kEditBox : kInnerBox);
    end();
    ZineCombo::resize(x, y, w, h);
}
void ZineCombo::resize(int x, int y, int w, int h) {
    Fl_Widget::resize(x, y, w, h);
    if (choice) {
        choice->resize(x, y, w, h);
        const int room = choice->picture_room();
        field->resize(x + 2 + room, y + 2, w - scrollbar_w - 4 - room, h - 4);
    } else {
        field->resize(x, y, w, edit_h);
        list->resize(x, y + edit_h, w, h - edit_h);
    }
}
void ZineCombo::select(int index) {
    const char* text = nullptr;
    if (choice) {
        choice->value(index);
        text = choice->text();
        if (index >= 0) picture = choice->picture_of_chosen();
    } else {
        list->select_item(index);
        text = list->text(index + 1);
    }
    field->set_text(text ? text : "");
    field->select_all();
}
void ZineCombo::step(int by) {
    const int next = index() + by, count = choice ? choice->count() : list->size();
    if (next < 0 || next >= count) return;
    select(next);
    do_callback();
}
void ZineCombo::paint(Fl_Color c, Fl_Color text) {
    field->color(c);
    field->textcolor(text);
    if (choice) choice->color(c);
    else list->color(c);
    if (list) list->textcolor(text);
    redraw();
}
void ZineCombo::draw() {
    if (choice && choice->damage()) field->redraw(); /* which covers a part of it */
    Fl_Group::draw();
    if (!choice || choice->pictures.empty()) return;
    fl_rectf(x() + 2, y() + 2, choice->picture_room(), h() - 4, choice->color());
    choice->draw_picture(picture, false, x() + 4, y() + 2, h() - 4);
}
int ZineCombo::handle(int event) {
    if (event == FL_PUSH && !Fl::event_inside(field)) field->take_focus();
    return Fl_Group::handle(event);
}
int ZineCombo::Field::handle(int event) {
    const int key = event == FL_KEYBOARD ? Fl::event_key() : 0;
    ZineCombo* const combo = (ZineCombo*)parent();
    const bool entered = key == FL_Enter || key == FL_KP_Enter;
    if (combo->tells_end && (entered || key == FL_Escape)) {
        tell_combo(combo, entered ? kEditEntered : kEditEscaped);
        return 1;
    }
    if (key != FL_Up && key != FL_Down && key != FL_F + 4) return ZineField::handle(event);
    if (key != FL_F + 4 && !Fl::event_state(FL_ALT)) combo->step(key == FL_Up ? -1 : 1);
    else if (combo->choice) combo->choice->drop();
    return 1;
}

/* Control registry: Win32 control id -> FLTK widget (storage declared
   with the globals above, where the window key guard reads it). The
   class is kept so a text update routes by kind: a value control's text is its
   value, not its name (WCAG 4.1.2). See fltk_update_control_text. */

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
    e->ground = w->color();
    e->box = w->box();
}

/* Deletes the registered controls of `parent`. */
static void delete_ctrls(const Fl_Group* parent) {
    int kept = 0;
    for (int i = 0; i < g_ctrl_count; i++) {
        if (g_ctrls[i].widget->parent() == parent) discard(g_ctrls[i].widget);
        else g_ctrls[kept++] = g_ctrls[i];
    }
    g_ctrl_count = kept;
}

static int ctrl_id_of(const Fl_Widget* wgt) {
    for (int i = 0; i < g_ctrl_count; i++) {
        if (g_ctrls[i].widget == wgt) return g_ctrls[i].id;
    }
    return 0;
}

static void tell_combo(const Fl_Widget* box, ComboAct act) {
    int id = ctrl_id_of(box);
    if (!id) id = ctrl_id_of(box->parent()); /* the list of a ZineCombo */
    if (id) emit(FLTK_EVT_COMBO, id, act);
}

/* Every guest control reports its activation, by pointer or keyboard, as a
   command: without it the highlight or value changes in silence and the guest
   is never told (WCAG 2.1.1, 4.1.2). */
static void ctrl_cb(Fl_Widget* w, void*) {
    const ZineList* list = as<ZineList>(w);
    const ZineChoice* choice = as<ZineChoice>(w);
    const ZineTabs* const tabs = as<ZineTabs>(w);
    if (const ZineCombo* combo = as<ZineCombo>(w)) return emit(FLTK_EVT_SELECT, ctrl_id_of(w), combo->index());
    if (as<ZineLink>(w)) return emit(FLTK_EVT_SELECT, ctrl_id_of(w), 0);
    if (!list && !choice && !tabs) return emit(FLTK_EVT_CLICK, ctrl_id_of(w), 0);
    emit(FLTK_EVT_SELECT, ctrl_id_of(w), list ? list->selected_item() : choice ? choice->value() : tabs->chosen);
}

/* Reports the text on each change by the user; value() from the guest calls nothing. */
static void edit_ctrl_cb(Fl_Widget* w, void*) {
    ZineEditor* lines = as<ZineEditor>(w);
    g_cb.control_text(ctrl_id_of(w), lines ? lines->text().c_str() : ((Fl_Input*)w)->value());
}

/* The same for the field of a combo box: a typed text is no entry of the list. */
static void combo_text_cb(Fl_Widget* w, void*) {
    ZineCombo* combo = (ZineCombo*)w->parent();
    if (combo->choice) combo->choice->value(-1);
    else combo->list->select_item(-1);
    g_cb.control_text(ctrl_id_of(combo), combo->field->value());
}

/* The same for a control whose text is its value. */
static void value_ctrl_cb(Fl_Widget* w, void*) { g_cb.control_text(ctrl_id_of(w), w->label()); }

/* The Static drawn left of (x, y) in `parent`, the FLTK twin of siblingCaption
   in app.js: it names the field beside it for a screen reader, which would
   otherwise announce a bare "edit" (WCAG 4.1.2). */
static std::string caption_beside(const Fl_Group* parent, int x, int y) {
    const Fl_Widget* best = nullptr;
    for (int i = 0; i < g_ctrl_count; i++) {
        const Fl_Widget* w = g_ctrls[i].widget;
        if ((w->parent() == parent || w->window() == parent) && strstr(g_ctrls[i].cls, "Static") && w->label() && *w->label() &&
            w->x() < x && abs(w->y() - y) < 18 && (!best || w->x() > best->x())) best = w;
    }
    if (!best) return "";
    return best->shortcut_label() ? without_mnemonics(best->label()) : best->label();
}

/* A disabled field or list has the color of the dialog. */
static void enable_ctrl(Fl_Widget* w, bool enabled) {
    if (enabled) w->activate();
    else w->deactivate();
    const ZineField* line = as<ZineField>(w);
    const ZineEditor* lines = as<ZineEditor>(w);
    if (ZineCombo* combo = as<ZineCombo>(w)) return combo->paint(enabled ? sys_window : sys_face, combo->field->textcolor());
    if (!line && !lines && !as<ZineChoice>(w) && !as<ZineAddress>(w)) return;
    const bool fixed = (line && line->readonly()) || (lines && lines->read_only);
    w->color(enabled && !fixed ? sys_window : sys_face);
    w->redraw();
}

/* A toolbar. In the flat style a button rises under the pointer. */
class ZineToolbar : public Fl_Widget {
public:
    struct Item {
        int left, width, command, flags; /* FLTK_TOOL_* */
        std::shared_ptr<Fl_RGB_Image> picture;
        std::string text;
    };
    std::vector<Item> items;
    int item_h = 0;
    bool flat = true, beside = false; /* the texts, of the pictures */

    ZineToolbar(int x, int y, int w, int h) : Fl_Widget(x, y, w, h) {}
    ~ZineToolbar() override;
    int handle(int event) override;
    /* No button is down any more. */
    void let_go();
    /* The button under the pointer, or -1. */
    int item_at_pointer() const;
    int top() const { return y() + (h() - item_h) / 2; }

protected:
    void draw() override;
    virtual void pick(int index, bool on_arrow) { emit(FLTK_EVT_TOOL, ctrl_id_of(this), index << 1 | (on_arrow ? 1 : 0)); }

private:
    int hovered = -1, pushed = -1;
    bool arrow_pushed = false;

    void draw_item(const Item& item, bool under, bool down) const;
};
ZineToolbar::~ZineToolbar() = default;

int ZineToolbar::item_at_pointer() const {
    const int left = Fl::event_x() - x(), row = Fl::event_y() - top();
    if (row < 0 || row >= item_h || left < 0 || left >= w()) return -1;
    for (size_t i = 0; i < items.size(); i++) {
        if (left >= items[i].left && left < items[i].left + items[i].width) return items[i].flags & FLTK_TOOL_SEPARATOR ? -1 : (int)i;
    }
    return -1;
}

void ZineToolbar::let_go() {
    pushed = -1;
    redraw();
}

int ZineToolbar::handle(int event) {
    int at = event == FL_LEAVE ? -1 : item_at_pointer();
    if (at >= 0 && items[(size_t)at].flags & FLTK_TOOL_DISABLED) at = -1;
    switch (event) {
        case FL_PUSH: {
            if (Fl::event_button() != FL_LEFT_MOUSE || at < 0) return 0;
            const Item& item = items[(size_t)at];
            arrow_pushed = item.flags & FLTK_TOOL_SPLIT && Fl::event_x() >= x() + item.left + item.width - split_w;
            hovered = pushed = at;
            redraw();
            if (arrow_pushed || item.flags & FLTK_TOOL_DROPS) pick(at, arrow_pushed); /* down until let_go() */
            return 1;
        }
        case FL_RELEASE:
            hovered = at;
            if (pushed >= 0 && !arrow_pushed && !(items[(size_t)pushed].flags & FLTK_TOOL_DROPS)) {
                const bool chosen = at == pushed;
                pushed = -1;
                if (chosen) pick(at, false);
            }
            break;
        case FL_ENTER: case FL_MOVE: case FL_DRAG: case FL_LEAVE:
            if (at == hovered) return 1;
            break;
        default:
            return Fl_Widget::handle(event);
    }
    hovered = at;
    redraw();
    return 1;
}

void ZineToolbar::draw_item(const Item& item, bool under, bool down) const {
    const bool checked = item.flags & FLTK_TOOL_CHECKED, enabled = !(item.flags & FLTK_TOOL_DISABLED);
    const int left = x() + item.left, face_w = item.width - (item.flags & FLTK_TOOL_SPLIT ? split_w : 0);
    const bool sunken = checked || (down && !arrow_pushed);
    if (checked && !down && !under) {
        /* Every other pixel white, as Windows fills a button that stays down. */
        fl_color(sys_hilight);
        for (int row = 1; row < item_h - 1; row++) {
            for (int column = 1 + row % 2; column < face_w - 1; column += 2) fl_point(left + column, top() + row);
        }
    }
    const auto edge = [&](int at, int width, bool in) {
        if (in && flat) edge_sunken(at, top(), width, item_h);
        else if (in) draw_frame(at, top(), width, item_h, sys_dk_shadow, sys_hilight), draw_frame(at + 1, top() + 1, width - 2, item_h - 2, sys_shadow, sys_face);
        else if (!flat) draw_frame(at, top(), width, item_h, sys_hilight, sys_dk_shadow), draw_frame(at + 1, top() + 1, width - 2, item_h - 2, sys_face, sys_shadow);
        else if (under || down) edge_raised(at, top(), width, item_h);
    };
    edge(left, face_w, sunken);
    const int shift = sunken ? 1 : 0, row = top() + shift;
    int column = left + shift, room = face_w - (item.flags & FLTK_TOOL_ARROW && !(item.flags & FLTK_TOOL_SPLIT) ? menu_arrow_w : 0);
    if (item.flags & FLTK_TOOL_SPLIT) {
        edge(left + face_w, split_w, down && arrow_pushed);
        const int moved = down && arrow_pushed ? 1 : 0;
        draw_arrowhead(left + face_w + split_w / 2 + moved, top() + item_h / 2 - 1 + moved, kDown, 3, enabled ? sys_text : sys_gray_text);
    } else if (item.flags & FLTK_TOOL_ARROW) {
        draw_arrowhead(column + room - 1, row + item_h / 2 - 1, kDown, 3, enabled ? sys_text : sys_gray_text);
    }
    /* The last row and column of a picture are the light edge of a disabled one. */
    const int picture_w = item.picture ? item.picture->w() - 1 : 0, picture_h = item.picture ? item.picture->h() - 1 : 0;
    if (item.text.empty()) {
        if (item.picture) item.picture->draw(column + (room - picture_w) / 2, row + (item_h - picture_h) / 2);
    } else if (beside) {
        if (item.picture) item.picture->draw(column + 4, row + (item_h - picture_h) / 2);
        column += item.picture ? 7 + picture_w : 5;
        draw_text(item.text.c_str(), column, row + (item_h - line_h) / 2, left + face_w - column, line_h, FL_ALIGN_LEFT, sys_text, enabled);
    } else {
        if (item.picture) item.picture->draw(column + (room - picture_w) / 2, row + 3);
        draw_text(item.text.c_str(), column + 1, row + item_h - line_h - 4, room - 2, line_h, FL_ALIGN_CENTER, sys_text, enabled);
    }
}

void ZineToolbar::draw() {
    fl_push_clip(x(), y(), w(), h());
    fl_rectf(x(), y(), w(), h(), sys_face);
    for (size_t i = 0; i < items.size(); i++) {
        const Item& item = items[i];
        if (!item.width) continue;
        if (!(item.flags & FLTK_TOOL_SEPARATOR)) {
            const bool under = hovered == (int)i;
            draw_item(item, under && pushed < 0, pushed == (int)i && (under || arrow_pushed || item.flags & FLTK_TOOL_DROPS));
        } else if (flat) {
            const int middle = x() + item.left + item.width / 2 - 1;
            fl_color(sys_shadow);
            fl_yxline(middle, top() + 1, top() + item_h - 2);
            fl_color(sys_hilight);
            fl_yxline(middle + 1, top() + 1, top() + item_h - 2);
        }
    }
    fl_pop_clip();
    redraw_above(this);
}

/* Creates the control in `parent`, at window coordinates, and registers it. */
static Fl_Widget* make_control(Fl_Group* parent, const char* cls, int id, int x, int cy, int w, int h,
                               unsigned style, unsigned exstyle, const char* text) {
    const std::string clean = without_cr(text);
    const char* const label = clean.c_str();
    const std::string caption = caption_beside(parent, x, cy);
    Fl_Widget* wid;
    Fl_Group::current(nullptr);

    if (strstr(cls, "Button")) {
        const unsigned bs_type = style & 0xF;
        /* BS_CHECKBOX, BS_AUTOCHECKBOX, BS_3STATE, BS_AUTO3STATE */
        const bool is_check = bs_type == 2 || bs_type == 3 || bs_type == 5 || bs_type == 6;
        const bool is_radio = bs_type == 4 || bs_type == 9; /* BS_RADIOBUTTON, BS_AUTORADIOBUTTON */
        Fl_Widget* b;
        if (bs_type == 7) {
            b = new ZineGroup(x, cy, w, h, label); /* BS_GROUPBOX */
        } else if (is_check || is_radio) {
            b = new ZineCheck(x, cy, w, h, label, is_radio);
        } else {
            ZineButton* push = new ZineButton(x, cy, w, h, label);
            push->edge = edge_of(exstyle, FL_NO_BOX);
            push->is_default = bs_type == 1; /* BS_DEFPUSHBUTTON */
            b = push;
        }
        b->callback(ctrl_cb);
        wid = b;
    } else if (strstr(cls, "SysTabControl32")) {
        ZineTabs* tabs = new ZineTabs(x, cy, w, h, style);
        /* The name for a screen reader (WCAG 4.1.2). */
        tabs->tooltip(label[0] ? label : "Tabs");
        tabs->callback(ctrl_cb);
        wid = tabs;
    } else if (strstr(cls, "Edit")) {
        const int most = 65535; /* what the guest's edit control holds */
        const bool read_only = (style & 0x800) != 0; /* ES_READONLY */
        if (style & 4) { /* ES_MULTILINE */
            ZineEditor* lines = new ZineEditor(x, cy, w, h, most, style);
            lines->read_only = read_only;
            lines->tab_nav(1);
            lines->set_text(label);
            lines->callback(edit_ctrl_cb);
            wid = lines;
        } else {
            ZineField* line = new ZineField(x, cy, w, h);
            line->keeps_selection = style & 0x100;
            if (style & 0x20) line->type(FL_SECRET_INPUT); /* ES_PASSWORD */
            line->set_text(label);
            line->maximum_size(most);
            line->readonly(read_only);
            line->callback(edit_ctrl_cb);
            line->when(FL_WHEN_CHANGED);
            wid = line;
        }
        if (read_only) wid->color(sys_face);
        wid->tooltip(caption.empty() ? "Text input" : caption.c_str());
    } else if (strstr(cls, "ListBox") || strstr(cls, "SysListView32") || strstr(cls, "SysTreeView32")) {
        ZineList* lb = new ZineList(x, cy, w, h, strstr(cls, "ListBox") ? ZineList::kBox
                                                 : strstr(cls, "List") ? ZineList::kView : ZineList::kTree, style);
        lb->tooltip(!caption.empty() ? caption.c_str() : label[0] ? label : (strstr(cls, "SysTreeView32") ? "Tree" : "List"));
        lb->callback(ctrl_cb);
        wid = lb;
    } else if (strstr(cls, "ComboBox") && (style & 3) != 3) {
        const bool simple = (style & 3) == 1; /* CBS_SIMPLE */
        ZineCombo* c = new ZineCombo(x, cy, w, h > combo_h && !simple ? combo_h : h, simple);
        if (c->choice) c->choice->list_h = h - combo_h;
        c->field->tooltip(caption.empty() ? "List" : caption.c_str());
        c->field->set_text(label);
        c->field->when(FL_WHEN_CHANGED);
        c->field->callback(combo_text_cb);
        c->tells_end = strstr(cls, "ComboBoxEx") != nullptr;
        c->callback(ctrl_cb);
        wid = c;
    } else if (strstr(cls, "ComboBox")) {
        /* The height includes the open list. */
        ZineChoice* c = new ZineChoice(x, cy, w, h > combo_h ? combo_h : h);
        c->list_h = h - combo_h;
        c->tooltip(caption.empty() ? "List" : caption.c_str());
        c->callback(ctrl_cb);
        wid = c;
    } else if (strstr(cls, "msctls_progress32")) {
        Fl_Progress* p = new ZineProgress(x, cy, w, h, (style & 1) != 0); /* PBS_SMOOTH */
        /* Tooltip is the AT name in FLTK; an unnamed bar announces as bare
           "progress" with no percent (WCAG 4.1.2). Same pattern as the
           tabs/list/slider below. */
        p->tooltip(label[0] ? label : "Progress");
        wid = p;
    } else if (strstr(cls, "msctls_statusbar32")) {
        wid = new ZineStatusBar(label);
    } else if (strstr(cls, "msctls_trackbar32")) {
        ZineTrackbar* sl = new ZineTrackbar(x, cy, w, h, style);
        /* Same tooltip-as-name pattern as the font/print fields (WCAG 4.1.2). */
        sl->tooltip(label[0] ? label : "Slider");
        wid = sl;
    } else if (strstr(cls, "msctls_updown32")) {
        ZineSpinner* sp = new ZineSpinner(x, cy, w, h, style);
        sp->tooltip(label[0] ? label : "Value");
        wid = sp;
    } else if (strstr(cls, "SysDateTimePick32")) {
        /* The text is the value, so the name for a screen reader is "Date" (WCAG 4.1.2). */
        wid = new ZineDate(x, cy, w, h, style, label);
        wid->tooltip("Date");
        wid->callback(value_ctrl_cb);
    } else if (strstr(cls, "SysHeader32")) {
        wid = new ZineHeader(x, cy, w, h, label);
    } else if (strcmp(cls, "ToolbarWindow32") == 0) {
        wid = new ZineToolbar(x, cy, w, h);
    } else if (strcmp(cls, "ReBarWindow32") == 0) {
        wid = new Fl_Box(style & 0x800000 ? FL_ENGRAVED_BOX : FL_FLAT_BOX, x, cy, w, h, nullptr); /* WS_BORDER */
        wid->color(sys_face);
    } else if (strcmp(cls, "SysLink") == 0) {
        wid = new ZineLink(x, cy, w, h, label);
        wid->callback(ctrl_cb);
    } else if (strcmp(cls, "ScrollBar") == 0) {
        ZineScrollBar* const bar = new ZineScrollBar(x, cy, w, h, (style & 1) != 0); /* SBS_VERT */
        bar->set_style(style);
        wid = bar;
    } else if (strcmp(cls, "SysMonthCal32") == 0) {
        wid = new ZineCalendar(x, cy, w, h, edge_of(exstyle, style & 0x800000 ? FL_BORDER_BOX : FL_FLAT_BOX), style, label); /* WS_BORDER */
        wid->tooltip("Calendar");
        wid->callback(value_ctrl_cb);
    } else if (strcmp(cls, "msctls_hotkey32") == 0) {
        wid = new ZineHotkey(x, cy, w, h, label);
        wid->tooltip("Shortcut key");
        wid->callback(value_ctrl_cb);
    } else if (strcmp(cls, "SysIPAddress32") == 0) {
        wid = new ZineAddress(x, cy, w, h, label);
        wid->tooltip("IP address");
        wid->callback(value_ctrl_cb);
    } else {
        /* An unknown control shows its text. The program paints a control of its own
           class on the canvas, which shows through. */
        const bool is_static = strstr(cls, "Static") != nullptr;
        const unsigned type = is_static ? style & 0x1F : 0;
        if (type == 3) { /* SS_ICON: the icon of the program until the guest has another */
            wid = new ZineText(style & 0x1000 ? FL_THIN_DOWN_BOX : edge_of(exstyle, FL_FLAT_BOX), x, cy, w, h, "", FL_ALIGN_TOP_LEFT);
            wid->image(program_icon());
        } else if (type == 14) { /* SS_BITMAP */
            wid = new ZineText(style & 0x1000 ? FL_THIN_DOWN_BOX : edge_of(exstyle, FL_NO_BOX), x, cy, w, h, "", 0); /* SS_SUNKEN */
        } else if (type == 0x10) { /* SS_ETCHEDHORZ: the top line of the frame */
            wid = new ZineText(FL_THIN_DOWN_FRAME, x, cy, w, 2, "", 0);
        } else if (type == 0x11) { /* SS_ETCHEDVERT: its left line */
            wid = new ZineText(FL_THIN_DOWN_FRAME, x, cy, 2, h, "", 0);
        } else if (!is_static && !label[0]) {
            wid = new ZineText(FL_NO_BOX, x, cy, w, h, "", FL_ALIGN_LEFT);
        } else if (type == 0x12) { /* SS_ETCHEDFRAME */
            wid = new ZineText(FL_ENGRAVED_FRAME, x, cy, w, h, "", 0);
        } else {
            /* SS_CENTER, SS_RIGHT. Words wrap where the box has room for a second line;
               one line is centered like the field beside it. */
            const Fl_Align side = type == 1 ? 0 : type == 2 ? FL_ALIGN_RIGHT : FL_ALIGN_LEFT;
            const Fl_Align lines = h >= 2 * line_h && !(style & 0x200) ? FL_ALIGN_TOP | FL_ALIGN_WRAP : 0; /* SS_CENTERIMAGE */
            const Fl_Boxtype edge = !is_static ? FL_FLAT_BOX : style & 0x1000 ? FL_THIN_DOWN_BOX /* SS_SUNKEN */ : edge_of(exstyle, FL_FLAT_BOX);
            wid = new ZineText(edge, x, cy, w, h, label, side | lines);
            wid->shortcut_label(is_static && !(style & 0x80)); /* SS_NOPREFIX */
        }
    }

    /* FLTK keeps the pointers it was given, and `label` ends with this call. */
    if (!as<ZineCalendar>(wid)) wid->copy_label(wid->label()); /* that has its own */
    wid->copy_tooltip(wid->tooltip());
    if (style & 0x08000000) enable_ctrl(wid, false); /* WS_DISABLED */
    if (!(style & 0x10000000)) wid->hide(); /* WS_VISIBLE */
    parent->add(wid);
    register_ctrl(id, wid, cls);
    if (strstr(cls, "msctls_statusbar32")) layout_statusbar();
    return wid;
}

static ZineStatusBar* find_statusbar(void) {
    for (int i = 0; i < g_ctrl_count; i++) {
        if (ZineStatusBar* bar = as<ZineStatusBar>(g_ctrls[i].widget)) return bar;
    }
    return nullptr;
}

/* Puts the bar on the bottom edge of the window. */
static void layout_statusbar(void) {
    if (ZineStatusBar* bar = find_statusbar()) bar->resize(0, g_window->h() - statusbar_h, g_window->w(), statusbar_h);
}

/* With no panes, part 0 is the text of the bar, as for set_statusbar_parts in
 * app.js. */
void fltk_statusbar_set_parts(int count) {
    ZineStatusBar* bar = find_statusbar();
    if (!bar) return;
    bar->copy_label(nullptr);
    bar->panes.assign((size_t)(count > 0 ? count : 0), std::string());
    bar->edges.clear();
    bar->redraw();
}

void fltk_statusbar_set_edges(const unsigned char* edges, int count) {
    ZineStatusBar* bar = find_statusbar();
    if (!bar) return;
    bar->edges.resize((size_t)count);
    if (count) memcpy(bar->edges.data(), edges, (size_t)count * sizeof(int));
    bar->redraw();
}

void fltk_statusbar_set_text(int part, const char* text) {
    ZineStatusBar* bar = find_statusbar();
    if (!bar) return;
    if (part >= 0 && part < (int)bar->panes.size()) bar->panes[(size_t)part] = text;
    else bar->copy_label(text);
    bar->redraw();
}

void fltk_update_control_text(int id, const char* text) {
    CtrlEntry* e = find_ctrl_entry(id);
    if (!e) return;
    Fl_Widget* w = e->widget;
    /* Route by kind, as the web path does (app.js update_control_text): the text
       of a value control is its value, not the tooltip name a screen reader
       speaks (WCAG 4.1.2), and Win32 keeps the text of a list or a tab control
       but never draws it. */
    if (as<ZineTabs>(w) || as<ZineProgress>(w) || as<ZineSpinner>(w)) return;
    if (as<ZineList>(w)) return;
    if (ZineCombo* combo = as<ZineCombo>(w)) return combo->field->set_text(text);
    if (as<ZineTrackbar>(w)) {
        char* end = nullptr;
        const long v = strtol(text, &end, 10);
        if (end != text && !*end) fltk_update_control_value(id, (int)v);
        return;
    }
    if (ZineField* line = as<ZineField>(w)) line->set_text(text);
    if (ZineEditor* lines = as<ZineEditor>(w)) lines->set_text(text);
    if (as<ZineField>(w) || as<ZineEditor>(w)) return;
    if (ZineDate* date = as<ZineDate>(w)) return date->set_value(text);
    if (ZineChoice* ch = as<ZineChoice>(w)) {
        ch->select(text);
        return;
    }
    /* Button/Static/status bar: the text is the visible caption. A button keeps
       the caption it has: one with no name is invisible to AT (WCAG 4.1.2). */
    if (!text[0] && (as<ZineButton>(w) || as<ZineCheck>(w))) return;
    if (ZineCalendar* calendar = as<ZineCalendar>(w)) return calendar->set_day(text);
    if (ZineAddress* address = as<ZineAddress>(w)) return address->set_text(text);
    w->copy_label(without_cr(text).c_str());
    /* The text may reach a pixel out of its box, see draw_lines. */
    if (as<ZineText>(w)) w->parent()->redraw();
}

void fltk_enable_control(int id, int enabled) {
    if (Fl_Widget* w = find_ctrl(id)) enable_ctrl(w, enabled != 0);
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
    if (Fl_Progress* p = as<ZineProgress>(w)) {
        p->value((float)value);
        name_progress(p);
    }
    if (Fl_Slider* sl = as<ZineTrackbar>(w)) sl->value(value);
    if (ZineCombo* const combo = as<ZineCombo>(w)) {
        combo->picture = value;
        combo->redraw();
    }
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
class ZineDialog : public Fl_Double_Window {
public:
    ZineButton* ok = nullptr;
    ZineButton* cancel = nullptr;
    ZineText* error = nullptr;    /* see add_error_slot */
    ZineField* refused = nullptr; /* the field it is about */
    /* Of a dialog of the guest: */
    bool guest = false;
    ZineMenuBar* bar = nullptr; /* once it has a menu */
    int behind = 0;             /* how many dialogs are under it */
    int focused = 0;            /* the control that had the focus when another dialog came over it */

    ZineDialog(int w, int h, const char* title);
    ~ZineDialog() override;
    int handle(int ev) override;
    void dismiss();
    /* Hides the dialog and gives the focus back to the widget that had it: left
       on a hidden dialog, a keyboard user tabs into nothing (WCAG 2.4.3). */
    void close();
    /* Takes the place of a dialog that is made anew. */
    void replace(const ZineDialog* old);
    /* Where the client area starts. */
    int top() const { return bar && bar->visible() ? menubar_h : 0; }

private:
    Fl_Widget* back;
};
ZineDialog::ZineDialog(int w, int h, const char* title) : Fl_Double_Window(w, h), back(Fl::focus()) {
    Fl::watch_widget_pointer(back); /* the guest may delete it meanwhile */
    copy_label(title);
    color(sys_face);
    callback([](Fl_Widget* self, void*) { ((ZineDialog*)self)->dismiss(); });
    /* In the middle of the dialog in front or of the program's window, as far as the
       screen allows. */
    Fl_Window* const under = Fl::modal() ? Fl::modal() : g_window;
    if (!under || !under->shown()) return;
    int left, above, width, height;
    Fl::screen_work_area(left, above, width, height, under->x(), under->y());
    position(std::max(left, std::min(under->x() + (under->w() - w) / 2, left + width - w)),
             std::max(above, std::min(under->y() + (under->h() - h) / 2, above + height - h)));
}
ZineDialog::~ZineDialog() { Fl::release_widget_pointer(back); }
int ZineDialog::handle(int ev) {
    if (ev == FL_PUSH) note_press();
    if (ev == FL_KEYDOWN && Fl::event_key() == FL_Escape) {
        dismiss();
        return 1;
    }
    if (ev == FL_KEYDOWN && (Fl::event_key() == FL_Enter || Fl::event_key() == FL_KP_Enter)) {
        ZineButton* push = as<ZineButton>(Fl::focus());
        /* In a field of several lines Enter is a line break. */
        const ZineEditor* lines = as<ZineEditor>(Fl::focus());
        if (!(lines && !lines->read_only) && run_button(push ? push : ok)) return 1;
    }
    /* What no control takes is the guest's, as in the main window. */
    if (guest) switch (ev) {
        case FL_PUSH:
            if (!Fl_Double_Window::handle(ev)) emit_button(FLTK_EVT_LDOWN, top());
            return 1;
        case FL_RELEASE:
            emit_button(FLTK_EVT_LUP, top());
            return 1;
        case FL_ENTER:
            Fl_Double_Window::handle(ev);
            show_cursor(this);
            return 1;
        case FL_MOVE:
            Fl_Double_Window::handle(ev);
            show_cursor(this);
            emit_mouse(FLTK_EVT_MOVE, top());
            return 1;
        case FL_DRAG:
            emit_mouse(FLTK_EVT_MOVE, top());
            return 1;
        default:
            break;
    }
    return Fl_Double_Window::handle(ev);
}
void ZineDialog::replace(const ZineDialog* old) {
    position(old->x(), old->y());
    back = old->back;
    focused = old->focused;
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
    return slot;
}
/* The modal ones share a slot: only one is ever open. */
static ZineDialog* new_host_dialog(int w, int h, const char* title) {
    static ZineDialog* slot = nullptr;
    return new_host_dialog(slot, w, h, title);
}

static ZineButton* add_button(int x, int y, int w, const char* label, Fl_Callback* cb, void* data = nullptr) {
    ZineButton* b = new ZineButton(x, y, w, button_h, label);
    b->callback(cb, data);
    return b;
}

/* The default button at (x, y) and Cancel at (dx, dy) from it. */
static void add_confirm_cancel(ZineDialog* win, int x, int y, int dx, int dy, const char* confirm, Fl_Callback* on_confirm,
                               void* data = nullptr) {
    win->ok = add_button(x, y, button_w, confirm, on_confirm, data);
    win->ok->is_default = true;
    win->cancel = add_button(x + dx, y + dy, button_w, "Cancel", [](Fl_Widget* b, void*) {
        emit(FLTK_EVT_CANCEL, 0, 0);
        dialog_of(b)->close();
    });
}
/* The two in the bottom right corner. */
static void add_confirm_cancel(ZineDialog* win, const char* confirm, Fl_Callback* on_confirm, void* data = nullptr) {
    add_confirm_cancel(win, win->w() - dialog_margin - 2 * button_w - dialog_gap, win->h() - dialog_margin - button_h, button_w + dialog_gap, 0,
                       confirm, on_confirm, data);
}

static void add_caption(int x, int y, int w, const char* text) {
    ZineText* b = new ZineText(FL_NO_BOX, x, y, w, line_h, nullptr, FL_ALIGN_LEFT);
    b->copy_label(text);
    b->shortcut_label(1);
}
/* A caption before the field at (x, y). */
static void add_field_caption(int x, int y, int w, const char* text) { add_caption(x, y + (edit_h - line_h) / 2, w, text); }

static void add_group(int x, int y, int w, int h, const char* text) { (new ZineGroup(x, y, w, h, nullptr))->copy_label(text); }

static ZineCheck* add_check(int x, int y, int w, const char* label, bool checked, bool is_round = false) {
    ZineCheck* b = new ZineCheck(x, y, w, 16, label, is_round);
    if (is_round) b->type(FL_RADIO_BUTTON);
    b->value(checked);
    return b;
}

/* Inline error slot, empty until a bad field needs its fix named in place, as
   the web twins do. */
static void add_error_slot(ZineDialog* win, int x, int y, int w, int lines = 1, Fl_Align align = FL_ALIGN_LEFT) {
    win->error = new ZineText(FL_FLAT_BOX, x, y, w, lines * line_h, "", align | FL_ALIGN_WRAP);
    win->error->labelcolor(sys_error);
}
/* Between `x` and the buttons in the bottom right corner, two lines high. */
static void add_error_slot(ZineDialog* win, int x) {
    add_error_slot(win, x, win->ok->y() + (button_h - 2 * line_h) / 2, win->ok->x() - dialog_gap - x, 2);
}

static void clear_field_error(Fl_Widget* field, void*) {
    ZineDialog* win = dialog_of(field);
    win->error->label("");
    if (win->refused) win->refused->box(kEditBox);
    if (win->refused) win->refused->redraw();
    win->refused = nullptr;
}
static void field_error(ZineField* bad, const char* msg) {
    clear_field_error(bad, nullptr);
    dialog_of(bad)->error->copy_label(msg);
    dialog_of(bad)->refused = bad;
    bad->box(kRefusedBox);
    bad->redraw();
    bad->take_focus();
    bad->insert_position(bad->size(), 0);
}

/* `name` becomes the tooltip, FLTK's only AT name: the neighboring captions
   are decoration, not associations, and an unnamed field is announced by its
   value alone (WCAG 4.1.2). */
static ZineField* add_field(int x, int y, int w, const char* name, const char* value) {
    ZineField* in = new ZineField(x, y, w, edit_h);
    in->tooltip(name);
    in->value(value);
    in->callback(clear_field_error);
    in->when(FL_WHEN_CHANGED);
    return in;
}

/* A field for a number from `lo` to `hi`, which count its last decimal place: 750 is 0.75
   with three. */
struct NumberField { ZineField* in; const char* name; int lo, hi, decimals; };

static std::string number_text(int value, int decimals) {
    int one = 1;
    for (int i = 0; i < decimals; i++) one *= 10;
    std::string places = one > 1 ? std::to_string(one + value % one).substr(1) : "";
    places.erase(places.find_last_not_of('0') + 1);
    return std::to_string(value / one) + (places.empty() ? "" : "." + places);
}

static NumberField add_number(int x, int y, int w, const char* name, int value, int lo, int hi, int decimals = 0) {
    return {add_field(x, y, w, name, number_text(value < lo ? lo : value > hi ? hi : value, decimals).c_str()), name, lo, hi, decimals};
}

/* Reads the whole field, not atoi's leading digits: "2x" is no page number. */
static bool parse_number(const NumberField& f, int* out) {
    const char* s = f.in->value();
    char* end = nullptr;
    long v = strtol(s, &end, 10);
    if (v < 0 || v > INT_MAX) return false;
    bool digits = end != s;
    const bool has_point = f.decimals && (*end == '.' || *end == ',');
    if (has_point) end++;
    for (int i = 0; i < f.decimals; i++) {
        const bool more = has_point && *end >= '0' && *end <= '9';
        v = v * 10 + (more ? *end++ - '0' : 0);
        digits |= more;
    }
    if (!digits || end[strspn(end, " \t")] || v < f.lo || v > f.hi) return false;
    *out = (int)v;
    return true;
}

/* parse_number for a confirmation: a bad value keeps the dialog open and says
   what the field takes, in the words of the web twin. */
static bool read_number(const NumberField& f, int* out) {
    if (parse_number(f, out)) return true;
    field_error(f.in, ("Enter a number from " + number_text(f.lo, f.decimals) + " to " + number_text(f.hi, f.decimals) + " for " + f.name + ".").c_str());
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
    if (ZineField* field = as<ZineField>(first)) field->select_all();
    Fl::check();
}

/* The MB_ICON* bits of the next message box. */
static int g_message_icon = 0;
void fltk_char_widths(unsigned short widths[256]) {
    fl_font(FL_HELVETICA, font_size);
    for (unsigned c = 0; c < 256; c++) widths[c] = c < ' ' ? 0 : (unsigned short)(fl_width(c) * 64 + 0.5);
}

/* Unicode of the CP1252 characters 0x80 to 0x9F; 0 for the five without one. */
static const unsigned short cp1252_high[32] = {
    0x20AC, 0, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0, 0x017D, 0,
    0, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0, 0x017E, 0x0178,
};
static unsigned cp1252_unicode(unsigned c) { return c >= 0x80 && c < 0xA0 ? cp1252_high[c - 0x80] : c; }

/* The guest's text editor: one of the two, or none. */
static ZineField* g_edit_line = nullptr;
static ZineEditor* g_edit_lines = nullptr;
static Fl_Widget* edit_widget(void) { return g_edit_lines ? (Fl_Widget*)g_edit_lines : g_edit_line; }

/* FLTK's name for the font of a guest, or for one like it. */
static std::string guest_font_name(const char* face, bool bold, bool italic, bool fixed_pitch) {
    const auto named = [face](const char* part) { return strcasestr(face, part) != nullptr; };
    const char* like = font_ui;
    if (fixed_pitch || named("Cour") || named("Consol") || named("Mono") || named("Fixedsys") || named("Terminal")) like = font_mono;
    else if (named("Times") || (named("Serif") && !named("Sans")) || named("Garamond") || named("Georgia") || named("Roman")) like = font_serif;
    const bool of_ui = !face[0] || strcasecmp(face, "Tahoma") == 0 || strcasecmp(face, "System") == 0 || named("MS Shell Dlg") || named("MS Sans Serif");
#ifdef __APPLE__
    (void)of_ui;
    std::string name = like; /* takes one family */
#else
    std::string name = of_ui ? like : std::string(face) + "," + like;
#endif
#if defined(FLTK_USE_CAIRO) || defined(__APPLE__)
    if (bold) name += " Bold";
    if (italic) name += " Italic";
#else
    name.insert(0, 1, bold && italic ? 'P' : bold ? 'B' : italic ? 'I' : ' '); /* Xft */
#endif
    return name;
}

/* The slots of FLTK's own fonts that the UI does not use: one for the font sheets, the
   others for controls. Those from FL_FREE_FONT on are Fl::set_fonts()'s. */
static const Fl_Font kSheetSlot = FL_ZAPF_DINGBATS, kFirstSlot = FL_COURIER_BOLD;
static char* g_slot_names[kSheetSlot + 1];

static void set_slot(Fl_Font slot, const std::string& name) {
    char* const before = g_slot_names[slot];
    if (before && name == before) return;
    g_slot_names[slot] = strdup(name.c_str());
    Fl::set_font(slot, g_slot_names[slot]); /* compares it with the name before */
    free(before);
}

/* Selects a font of the height a LOGFONT has, and returns its size. */
static int select_font(Fl_Font font, int height) {
    int size = std::min(height < 0 ? -std::max(height, -999) : height ? height : font_size, 200);
    fl_font(font, size);
    while (height > 0 && size > 1 && fl_height() > height) fl_font(font, --size);
    return size;
}

static bool slot_in_use(Fl_Font slot) {
    for (int i = 0; i < g_ctrl_count; i++) if (g_ctrls[i].widget->labelfont() == slot) return true;
    return edit_widget() && edit_widget()->labelfont() == slot;
}

/* A font for a control; that of the UI when all slots are taken. */
static Fl_Font slot_of(const std::string& name) {
    if (name == font_ui) return FL_HELVETICA;
    if (name == font_mono) return FL_COURIER;
    for (Fl_Font slot = kFirstSlot; slot < kSheetSlot; slot++) if (g_slot_names[slot] && name == g_slot_names[slot]) return slot;
    for (Fl_Font slot = kFirstSlot; slot < kSheetSlot; slot++) {
        if (g_slot_names[slot] && slot_in_use(slot)) continue;
        set_slot(slot, name);
        return slot;
    }
    return FL_HELVETICA;
}

static Fl_Font menu_font(const Fl_Menu_Item* item) {
    return item->labelfont_ ? slot_of(guest_font_name("", true, false, false)) : FL_HELVETICA;
}

/* A field keeps the font for its label too, by which slot_in_use() finds it. */
static void give_font(Fl_Widget* wid, const char* face, int height, int bold, int italic, int fixed_pitch) {
    if (!wid) return;
    const Fl_Font font = slot_of(guest_font_name(face, bold != 0, italic != 0, fixed_pitch != 0));
    const int size = select_font(font, height);
    if (as<ZineLink>(wid) || as<ZineCalendar>(wid) || as<ZineHotkey>(wid) || as<ZineTabs>(wid)) return; /* they have the font of the UI */
    wid->labelfont(font);
    wid->labelsize(size);
    if (ZineField* field = as<ZineField>(wid)) use_font(field, font, size);
    if (ZineEditor* lines = as<ZineEditor>(wid)) lines->use_font(font, size);
    if (ZineList* list = as<ZineList>(wid)) list->use_font(font, size);
    if (ZineCombo* combo = as<ZineCombo>(wid)) {
        use_font(combo->field, font, size);
        if (combo->choice) {
            combo->choice->labelfont(font);
            combo->choice->labelsize(size);
        }
        if (combo->list) combo->list->use_font(font, size);
    }
    wid->redraw();
    if (wid->parent()) wid->parent()->redraw(); /* a label has no ground of its own */
}

void fltk_set_control_font(int id, const char* face, int height, int bold, int italic, int fixed_pitch, int underline, int strike_out) {
    Fl_Widget* const wid = find_ctrl(id);
    if (ZineText* text = as<ZineText>(wid)) {
        text->underline = underline != 0;
        text->strike_out = strike_out != 0;
    }
    give_font(wid, face, height, bold, italic, fixed_pitch);
}

void fltk_edit_font(const char* face, int height, int bold, int italic, int fixed_pitch) {
    give_font(edit_widget(), face, height, bold, italic, fixed_pitch);
}

int fltk_draw_font(const char* face, int height, int bold, int italic, int fixed_pitch, fltk_font_sheet* sheet) {
    enum { kFirst = 32, kColumns = 16, kRows = (256 - kFirst) / kColumns, kTallest = 200 };
    if (height == 0) height = 13;
    if (height > kTallest || height < -kTallest) return 0;
    char text[256][5];
    int length[256] = {};
    Fl_Image_Surface probe(1, 1);
    Fl_Surface_Device::push_current(&probe);
    set_slot(kSheetSlot, guest_font_name(face, bold != 0, italic != 0, fixed_pitch != 0));
    select_font(kSheetSlot, height);
    const int line = fl_height();
    sheet->descent = fl_descent();
    sheet->ascent = line - sheet->descent;
    sheet->indent = line / 4 + 1;
    sheet->widest = 1;
    double letters = 0;
    for (unsigned c = 0; c < 256; c++) {
        const unsigned unicode = cp1252_unicode(c);
        if (c >= kFirst && unicode) length[c] = fl_utf8encode(unicode, text[c]);
        const double advance = length[c] ? fl_width(text[c], length[c]) : 0;
        sheet->advances[c] = (unsigned short)(advance + 0.5);
        sheet->widest = std::max<int>(sheet->widest, sheet->advances[c]);
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')) letters += sheet->advances[c];
    }
    Fl_Surface_Device::pop_current();
    sheet->average_width = std::max(1, (int)(letters / 52 + 0.5));
    sheet->cell_width = sheet->indent + sheet->widest + line / 3 + 1;

    const int w = sheet->cell_width * kColumns, h = line * kRows;
    Fl_Image_Surface surface(w, h);
    Fl_Surface_Device::push_current(&surface);
    fl_color(FL_BLACK);
    fl_rectf(0, 0, w, h);
    fl_color(FL_WHITE);
    select_font(kSheetSlot, height);
    for (int c = kFirst; c < 256; c++) {
        const int cell_x = (c - kFirst) % kColumns * sheet->cell_width, cell_y = (c - kFirst) / kColumns * line;
        if (!length[c]) continue;
        fl_push_clip(cell_x, cell_y, sheet->cell_width, line);
        fl_draw(text[c], length[c], cell_x + sheet->indent, cell_y + sheet->ascent);
        fl_pop_clip();
    }
    Fl_Surface_Device::pop_current();
    const std::unique_ptr<Fl_RGB_Image> image(surface.image());
    if (!image || image->data_w() != w || image->data_h() != h) return 0;
    const int depth = image->d(), stride = image->ld() ? image->ld() : w * depth;
    const unsigned char* const pixels = (const unsigned char*)image->data()[0];
    unsigned char* const coverage = new unsigned char[(size_t)w * (size_t)h];
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) coverage[y * w + x] = pixels[y * stride + x * depth + (depth > 2 ? 1 : 0)];
    sheet->coverage = coverage;
    return 1;
}

void fltk_message_box_icon(int icon) { g_message_icon = icon; }

/* The picture of a message box, or null when it has none. */
static Fl_RGB_Image* message_picture(int icon) {
    static const char* const sources[] = {kErrorSvg, kQuestionSvg, kWarningSvg, kInfoSvg};
    static Fl_RGB_Image* made[] = {nullptr, nullptr, nullptr, nullptr};
    const int i = (icon >> 4 & 0xF) - 1;
    if (i == 7) return program_icon(); /* MB_USERICON */
    if (i < 0 || i > 3) return nullptr;
    if (!made[i]) made[i] = new_icon(sources[i]);
    return made[i];
}

/* A message box as wide as its text, which wraps at message_w and scrolls past
   message_h, so the buttons stay reachable. Buttons are counted from 0; Escape
   and the close box answer with `cancel_index`. */
int fltk_message_box(const char* title, const char* text, const char* const* labels, int n,
                     int default_index, int cancel_index) {
    static int answer;
    Fl_RGB_Image* const picture = message_picture(g_message_icon);
    g_message_icon = 0;
    const int text_x = dialog_margin + (picture ? icon_size + dialog_margin : 0);
    const int most_w = Fl::w() < message_w + 80 ? Fl::w() - 80 : message_w, most_h = Fl::h() < message_h + 100 ? (Fl::h() - 100) / line_h * line_h : message_h;

    fl_font(FL_HELVETICA, font_size);
    int each_w = button_w;
    for (int i = 0; i < n; i++) {
        const int label_w = (int)fl_width(without_mnemonics(labels[i]).c_str()) + 20;
        if (label_w > each_w) each_w = label_w;
    }
    const std::string clean = without_cr(text);
    int text_w = 0, text_h = 0;
    fl_measure(clean.c_str(), text_w, text_h, 0);
    if (text_w > most_w) {
        text_w = most_w;
        fl_measure(clean.c_str(), text_w, text_h, 0);
    }
    /* A word wider than the box scrolls sideways. */
    const int body_w = (text_w > most_w ? most_w : text_w + 2) + (text_h > most_h ? Fl::scrollbar_size() : 0);
    const int body_h = (text_h > most_h ? most_h : text_h) + (text_w > most_w ? Fl::scrollbar_size() : 0);
    const int row_h = picture && body_h < icon_size ? icon_size : body_h;
    const int buttons_w = n * (each_w + dialog_gap) - dialog_gap, title_w = (int)fl_width(title) + 60;
    int w = text_x + body_w;
    if (w < dialog_margin + buttons_w) w = dialog_margin + buttons_w;
    if (w < title_w && title_w <= most_w) w = title_w;
    w += dialog_margin;

    ZineDialog win(w, row_h + button_h + 3 * dialog_margin, title);
    Fl_Box icon(FL_NO_BOX, dialog_margin, dialog_margin, icon_size, icon_size, nullptr);
    icon.image(picture);
    /* A descender of the last line may reach out of the text, see draw_lines. */
    ZineScroll body(text_x, dialog_margin + (row_h - body_h) / 2, text_h > most_h ? w - dialog_margin - text_x : body_w, body_h + 1);
    ZineText message(FL_NO_BOX, body.x(), body.y(), text_w + 2, text_h, clean.c_str(), FL_ALIGN_TOP_LEFT | FL_ALIGN_WRAP);
    body.end();
    int x = (w - buttons_w) / 2;
    for (int i = 0; i < n; i++, x += each_w + dialog_gap) {
        ZineButton* b = add_button(x, row_h + 2 * dialog_margin, each_w, labels[i], [](Fl_Widget* pressed, void* index) {
            answer = (int)(intptr_t)index;
            dialog_of(pressed)->close();
        }, (void*)(intptr_t)i);
        if (i == default_index) win.ok = b;
        if (i == cancel_index) win.cancel = b;
    }
    win.ok->is_default = true;
    show_host_dialog(&win, win.ok);
    while (win.shown()) Fl::wait();
    return answer;
}

/* Rows of wells to choose a basic color from, by pointer or arrow keys. */
class ZineSwatches : public Fl_Widget {
public:
    static const int kFrame = 3; /* room around the wells for the frame of the chosen one */
    static const int kWidth = (swatch_columns - 1) * swatch_pitch_x + swatch_w + 2 * kFrame, kHeight = 5 * swatch_pitch_y + swatch_h + 2 * kFrame;

    int chosen = -1;

    ZineSwatches(int x, int y) : Fl_Widget(x - kFrame, y - kFrame, kWidth, kHeight) {}
    ~ZineSwatches() override;
    int handle(int event) override;
    /* Marks the first well of that color, or none. */
    void show_color(unsigned rgb) {
        for (chosen = swatch_count - 1; chosen >= 0 && basic_colors[chosen] != rgb; chosen--) {}
        redraw();
    }

protected:
    void draw() override;

private:
    void choose(int well) {
        if (well < 0 || well >= swatch_count) return;
        chosen = well;
        redraw();
        do_callback();
    }
};
ZineSwatches::~ZineSwatches() = default;

int ZineSwatches::handle(int event) {
    if (event == FL_FOCUS || event == FL_UNFOCUS) {
        redraw();
        return 1;
    }
    if (event == FL_PUSH) {
        const int column = (Fl::event_x() - x()) / swatch_pitch_x, row = (Fl::event_y() - y()) / swatch_pitch_y;
        Fl::focus(this);
        choose((row > 5 ? 5 : row) * swatch_columns + (column > 7 ? 7 : column));
        return 1;
    }
    if (event != FL_KEYBOARD) return Fl_Widget::handle(event);
    int step = 0;
    switch (Fl::event_key()) {
        case FL_Left: step = -1; break;
        case FL_Right: step = 1; break;
        case FL_Up: step = -swatch_columns; break;
        case FL_Down: step = swatch_columns; break;
        default: return 0;
    }
    choose(chosen < 0 ? 0 : chosen + step);
    return 1;
}

void ZineSwatches::draw() {
    fl_rectf(x(), y(), w(), h(), sys_face);
    for (int i = 0; i < swatch_count; i++) {
        const int left = x() + kFrame + i % swatch_columns * swatch_pitch_x, top = y() + kFrame + i / swatch_columns * swatch_pitch_y;
        draw_edge_box<edge_well>(left, top, swatch_w, swatch_h, (Fl_Color)(basic_colors[i] << 8));
        if (i == chosen) draw_frame(left - 2, top - 2, swatch_w + 4, swatch_h + 4, sys_frame, sys_frame);
        if (i == (chosen < 0 ? 0 : chosen) && Fl::focus() == this) draw_focus_dots(left - 3, top - 3, swatch_w + 6, swatch_h + 6);
    }
}

static Fl_Color_Chooser* g_color_chooser = nullptr;
static ZineSwatches* g_color_basic = nullptr;
static ZineText* g_color_sample = nullptr;
static NumberField g_color_channels[3]; /* red, green, blue */
static ZineField* g_color_hex = nullptr;

static unsigned chosen_color(void) {
    const auto channel = [](double v) { return (unsigned)(v * 255.0 + 0.5); };
    return channel(g_color_chooser->r()) << 16 | channel(g_color_chooser->g()) << 8 | channel(g_color_chooser->b());
}
/* In every part of the dialog but `typed`, the field the color was typed in. */
static void show_chosen_color(const Fl_Widget* typed) {
    const unsigned rgb = chosen_color();
    clear_field_error(g_color_hex, nullptr);
    g_color_basic->show_color(rgb);
    g_color_sample->color((Fl_Color)(rgb << 8));
    g_color_sample->redraw();
    char text[16];
    for (int i = 0; i < 3; i++) {
        snprintf(text, sizeof(text), "%u", rgb >> (16 - 8 * i) & 0xFF);
        if (g_color_channels[i].in != typed) g_color_channels[i].in->value(text);
    }
    snprintf(text, sizeof(text), "%06X", rgb);
    if (g_color_hex != typed) g_color_hex->value(text);
}
static void choose_color(unsigned rgb) {
    g_color_chooser->rgb((rgb >> 16 & 0xFF) / 255.0, (rgb >> 8 & 0xFF) / 255.0, (rgb & 0xFF) / 255.0);
}

static bool parse_hex(unsigned* rgb) {
    const char* digits = g_color_hex->value();
    if (*digits == '#') digits++;
    if (strlen(digits) != 6 || strspn(digits, "0123456789abcdefABCDEF") != 6) return false;
    *rgb = (unsigned)strtoul(digits, nullptr, 16);
    return true;
}
/* Follows what is typed as far as it is a color. */
static void type_color(Fl_Widget* field, void*) {
    clear_field_error(field, nullptr);
    unsigned rgb = 0;
    if (field == g_color_hex) {
        if (!parse_hex(&rgb)) return;
    } else {
        for (const NumberField& f : g_color_channels) {
            int channel = 0;
            if (!parse_number(f, &channel)) return;
            rgb = rgb << 8 | (unsigned)channel;
        }
    }
    choose_color(rgb);
    show_chosen_color(field);
}

void fltk_open_color_dialog(unsigned initial) {
    const int right = dialog_margin + 200 + 18, top = 31, hue_w = 118, level_w = 18, height = 126;
    const int captions = right + hue_w + dialog_gap + level_w + 11, fields = captions + 38, field_w = 56;
    ZineDialog* win = new_host_dialog(fields + field_w + dialog_margin, 201, "Color");
    add_caption(dialog_margin, dialog_margin, 200, "&Basic colors:");
    g_color_basic = new ZineSwatches(dialog_margin + 2, top);
    g_color_basic->tooltip("Basic colors");
    g_color_basic->callback([](Fl_Widget* w, void*) {
        const int chosen = ((ZineSwatches*)w)->chosen;
        choose_color(basic_colors[chosen]);
        show_chosen_color(nullptr);
        ((ZineSwatches*)w)->chosen = chosen; /* two pairs of wells have the same color */
    });
    add_caption(right, dialog_margin, 200, "Custom color:");
    g_color_chooser = new Fl_Color_Chooser(right, top, hue_w + dialog_gap + level_w, height);
    /* FLTK exposes the tooltip as the AT name; an unnamed chooser is
       announced bare, with no word for what it picks (WCAG 4.1.2). */
    g_color_chooser->tooltip("Color");
    g_color_chooser->callback([](Fl_Widget*, void*) { show_chosen_color(nullptr); });
    g_color_chooser->resizable(nullptr);
    /* The chooser's own fields and its list of notations have FLTK's look; the ones
       below stand in for them. */
    for (int i = 0; i < g_color_chooser->children(); i++) {
        Fl_Widget* part = g_color_chooser->child(i);
        if (as<Flcc_HueBox>(part)) {
            part->resize(right, top, hue_w, height);
            part->tooltip("Hue and saturation");
        } else if (as<Flcc_ValueBox>(part)) {
            part->resize(right + hue_w + dialog_gap, top, level_w, height);
            part->tooltip("Brightness");
        } else {
            part->hide();
        }
    }
    g_color_chooser->end();
    static const char* const names[3][2] = {{"&Red:", "Red"}, {"&Green:", "Green"}, {"Bl&ue:", "Blue"}};
    const int pitch = (height - edit_h) / 3;
    for (int i = 0; i < 3; i++) {
        add_field_caption(captions, top + i * pitch, fields - captions, names[i][0]);
        g_color_channels[i] = add_number(fields, top + i * pitch, field_w, names[i][1], 0, 0, 255);
        g_color_channels[i].in->callback(type_color);
    }
    add_field_caption(captions, top + 3 * pitch, fields - captions, "&Hex:");
    g_color_hex = add_field(fields, top + 3 * pitch, field_w, "Hex", "");
    g_color_hex->callback(type_color);

    add_field_caption(dialog_margin, 168, 36, "Color:");
    g_color_sample = new ZineText(FL_DOWN_BOX, dialog_margin + 38, 167, 64, button_h, "", 0);
    add_confirm_cancel(win, "OK", [](Fl_Widget* w, void*) {
        int channel = 0;
        unsigned rgb = 0;
        for (const NumberField& f : g_color_channels) if (!read_number(f, &channel)) return;
        if (!parse_hex(&rgb)) { field_error(g_color_hex, "Enter six hex digits, such as 3A6EA5."); return; }
        emit(FLTK_EVT_COLOR_SEL, (int)rgb, 0);
        dialog_of(w)->close();
    });
    add_error_slot(win, dialog_margin + 38 + 64 + dialog_margin);
    choose_color(initial); /* 0x00RRGGBB */
    show_chosen_color(nullptr);
    show_host_dialog(win, g_color_basic);
}

/* Gives a window the guest's cursor while the pointer is on what the guest draws or on a
   text. The controls have their own. */
static void show_cursor(Fl_Window* window) {
    Fl_Widget* const under = Fl::belowmouse();
    if (is_hourglass() || !under || under == window || under == g_canvas || as<ZinePane>(under) || as<ZineText>(under) || as<ZineGroup>(under)) {
        if (g_cursor_on != window) put_cursor(window);
        g_cursor_on = window;
        return;
    }
    if (g_cursor_on != window) return;
    g_cursor_on = nullptr;
    window->cursor(as<ZineField>(under) || as<ZineEditor>(under) ? FL_CURSOR_INSERT : FL_CURSOR_DEFAULT);
}

void fltk_set_cursor(int id, const unsigned char* rgba, int len, int w, int h, int hot_x, int hot_y) {
    const bool waited = is_hourglass();
    delete g_cursor_picture;
    g_cursor_picture = nullptr;
    g_cursor = id;
    g_cursor_x = hot_x;
    g_cursor_y = hot_y;
    if (id < 0 && w > 0 && h > 0 && w <= 256 && h <= 256 && len == w * h * 4) {
        unsigned char* const pixels = new unsigned char[(size_t)len];
        memcpy(pixels, rgba, (size_t)len);
        g_cursor_picture = new Fl_RGB_Image(pixels, w, h, 4);
        g_cursor_picture->alloc_array = 1;
    }
    for (const CursorArt& art : kCursorArt) if (art.id == id) {
        g_cursor_picture = picture_of(art);
        g_cursor_x = art.hot_x;
        g_cursor_y = art.hot_y;
    }
    if (waited || is_hourglass()) for (Fl_Window* window = Fl::first_window(); window; window = Fl::next_window(window)) {
        if (is_hourglass()) put_cursor(window);
        else window->cursor(FL_CURSOR_DEFAULT);
    }
    g_cursor_on = nullptr;
    Fl_Widget* const under = Fl::belowmouse();
    Fl_Window* const window = under ? under->top_window() : nullptr;
    const ZineDialog* const dialog = as<ZineDialog>(window);
    if (window && (window == g_window || (dialog && dialog->guest))) show_cursor(window);
}

static Fl_Color color_of(unsigned rgb) { return fl_rgb_color((rgb >> 16) & 0xFF, (rgb >> 8) & 0xFF, rgb & 0xFF); }

void fltk_set_control_colors(int id, int ground, unsigned color, unsigned text) {
    const CtrlEntry* const e = find_ctrl_entry(id);
    if (!e) return;
    Fl_Widget* const wid = e->widget;
    const Fl_Color shade = ground == 2 ? color_of(color) : e->ground, ink_of_text = text ? color_of(text) : sys_window_text;
    if (ZineCombo* combo = as<ZineCombo>(wid)) return combo->paint(ground == 2 ? shade : sys_window, ink_of_text);
    wid->color(shade);
    if (ZineField* field = as<ZineField>(wid)) field->textcolor(ink_of_text);
    else if (ZineEditor* lines = as<ZineEditor>(wid)) lines->textcolor(ink_of_text);
    else if (ZineList* list = as<ZineList>(wid)) list->textcolor(ink_of_text);
    else wid->labelcolor(text ? ink_of_text : sys_text);
    if (e->box == FL_FLAT_BOX) wid->box(ground == 1 ? FL_NO_BOX : FL_FLAT_BOX);
    if (wid->box() == FL_NO_BOX && wid->parent()) wid->parent()->redraw();
    wid->redraw();
}

void fltk_set_listbox_items(int id, const char* items, int count, const unsigned char* shapes, int rows, int selected, int keep, int reveal) {
    Fl_Widget* wid = find_ctrl(id);
    if (!wid) return;
    const ZineCombo* combo = as<ZineCombo>(wid);
    ZineList* lb = combo ? combo->list : as<ZineList>(wid);
    ZineChoice* ch = combo ? combo->choice : as<ZineChoice>(wid);
    if (!lb && !ch) return;
    const int top = lb && keep ? lb->vposition() : 0, across = lb && keep ? lb->hposition() : 0;
    if (lb) lb->remove_all();
    std::vector<ZineChoice::Entry> entries;
    const char* const end = items + count;
    /* An empty line is a row too, so that the guest's row numbers hold. */
    for (const char* start = items; count && start <= end;) {
        const char* stop = (const char*)memchr(start, '\n', (size_t)(end - start));
        const std::string line(start, stop ? stop : end);
        start = (stop ? stop : end) + 1;
        if (lb) lb->add(line.c_str());
        if (ch) entries.emplace_back(line);
    }
    for (size_t i = 0; ch && rows == (int)entries.size() && i < entries.size(); i++) {
        RowShape shape;
        memcpy(&shape, shapes + i * sizeof shape, sizeof shape);
        entries[i].icon = shape.images[0];
        entries[i].chosen_icon = shape.images[1];
        entries[i].level = shape.state;
    }
    if (ch) ch->take(std::move(entries));
    if (lb && rows) lb->shape_rows(shapes, rows);
    if (lb || selected >= 0) fltk_set_control_selection(id, selected);
    if (lb) lb->scroll_to(top, across);
    if (lb && reveal >= 0) lb->reveal_item(reveal);
    wid->redraw();
}

void fltk_set_list_pictures(int id, int states, int w, int h, const unsigned char* rgba, int len) {
    Fl_Widget* const wid = find_ctrl(id);
    if (ZineList* list = as<ZineList>(wid)) list->set_pictures(states != 0, w, h, rgba, len);
    if (ZineTabs* tabs = as<ZineTabs>(wid)) tabs->pictures = pictures_of(w, h, rgba, len);
    if (ZineChoice* choice = as<ZineChoice>(wid)) choice->set_pictures(w, h, rgba, len);
    ZineCombo* const combo = as<ZineCombo>(wid);
    if (!combo || !combo->choice) return;
    combo->choice->set_pictures(w, h, rgba, len);
    combo->resize(combo->x(), combo->y(), combo->w(), combo->h()); /* the field makes room */
}

void fltk_set_tabs(int id, const char* texts, const unsigned char* shapes, int count, int selected, int tab_height, int height) {
    ZineTabs* const bar = as<ZineTabs>(find_ctrl(id));
    if (!bar) return;
    bar->tabs.clear();
    for (size_t i = 0; i < (size_t)count; i++) {
        int shape[4]; /* TabShape */
        memcpy(shape, shapes + i * sizeof shape, sizeof shape);
        const size_t length = strcspn(texts, "\n");
        bar->tabs.push_back({std::string(texts, length), shape[0], shape[1], shape[2], shape[3]});
        texts += length + (texts[length] ? 1 : 0);
    }
    bar->tab_h = tab_height;
    bar->strip_h = height;
    bar->choose(selected < count ? selected : -1);
}

void fltk_reveal_row(int id, int index) {
    if (ZineList* list = as<ZineList>(find_ctrl(id))) list->reveal_item(index);
}

void fltk_set_list_columns(int id, const char* names, int len, const unsigned char* shape, int count, int looks) {
    ZineList* list = as<ZineList>(find_ctrl(id));
    if (!list) return;
    std::vector<ZineList::Column> columns;
    const char* const end = names + len;
    for (int i = 0; i < count; i++) {
        const char* stop = std::find(names, end, '\n');
        int form[2]; /* width, LVCFMT_* */
        memcpy(form, shape + (size_t)i * sizeof form, sizeof form);
        columns.push_back({std::string(names, stop), form[0], form[1] == 1 ? FL_ALIGN_RIGHT : form[1] == 2 ? FL_ALIGN_CENTER : FL_ALIGN_LEFT});
        names = stop == end ? end : stop + 1;
    }
    list->set_columns(columns, (looks & 1) != 0, (looks & 2) != 0);
}

void fltk_set_date(int id, const char* day, const char* clock, int none, const char* format) {
    Fl_Widget* const w = find_ctrl(id);
    if (ZineCalendar* calendar = as<ZineCalendar>(w)) calendar->set_day(day);
    ZineDate* const date = as<ZineDate>(w);
    if (!date) return;
    date->set_format(format);
    date->set_value((std::string(day) + " " + clock).c_str());
    if (none) date->set_value("");
}

void fltk_set_control_checked(int id, int checked) {
    if (ZineCheck* box = as<ZineCheck>(find_ctrl(id))) box->value(checked ? 1 : 0);
}

void fltk_update_control_range(int id, int min, int max) {
    Fl_Widget* w = find_ctrl(id);
    if (Fl_Progress* p = as<ZineProgress>(w)) {
        /* A guest PBM_SETRANGE with max <= min has no span to fill; handing
           FLTK an inverted/degenerate range makes its draw divide by the
           (non-positive) span. Collapse to the empty interval at min, the
           same value the web backend reports for a degenerate range. */
        p->minimum((float)min);
        p->maximum((float)(max > min ? max : min));
        name_progress(p);
    }
    /* The value moves inside the new range, as Win32 moves the position. */
    if (Fl_Slider* sl = as<ZineTrackbar>(w)) {
        sl->bounds(min, max);
        sl->value(sl->clamp(sl->value()));
    }
    if (ZineSpinner* sp = as<ZineSpinner>(w)) {
        sp->idle = min == max;
        sp->redraw();
    }
}

/* ─────────────────────────────────── modal dialogs */

/* Dialog-unit -> pixel scale (matches the web frontend) */
static const float DLG_SCALE_X = 1.75f;
static const float DLG_SCALE_Y = 1.875f;

// Dialog-unit -> pixel conversion shared with the web renderer, which
// rounds (Math.round in app.js). A bare (int) cast would truncate: a 10-unit
// control would land at 17px here and 18px on the web path (10 * 1.75 = 17.5).
// Round to nearest, half away from zero for negative origins, matching the web
// path and MapDialogRect.
static int dlgToPx(float units, float scale) {
    float px = units * scale;
    return (int)(px >= 0.0f ? px + 0.5f : px - 0.5f);
}

static ZineDialog* g_dialog = nullptr;

/* The window of the guest in front, and where its client area starts. */
static Fl_Window* front_window() { return g_dialog && g_dialog->shown() ? (Fl_Window*)g_dialog : g_window; }
static int client_top(const Fl_Window* window) { return window == g_dialog ? g_dialog->top() : bar_h(); }

int fltk_menu_popup(int x, int y, int alignment) {
    Fl_Window* const window = front_window();
    if (window) return popup_menu(window, x, y + client_top(window), alignment);
    free_menu(take_menu());
    return 0;
}

/* The control of the guest under the pointer. Group boxes and labels let it through. */
static Fl_Widget* control_at(const Fl_Window* window, bool disabled_too = false) {
    Fl_Widget* found = nullptr;
    for (int i = 0; i < g_ctrl_count; i++) {
        Fl_Widget* const w = g_ctrls[i].widget;
        if (w->window() != window || !w->visible_r() || (!disabled_too && !w->active_r()) || !Fl::event_inside(w) || as<ZineGroup>(w) || as<ZineText>(w)) continue;
        if (!found || w->parent()->find(w) > found->parent()->find(found)) found = w;
    }
    return found;
}

/* Asks the guest for a tip. The tools of the file dialog have their own. */
static bool show_file_tip(void);
static void pointer_rests(void*) {
    Fl_Window* const window = g_rest.window;
    if (!window || !window->shown() || (Fl::modal() && Fl::modal() != window)) return;
    if (show_file_tip()) return;
    const int row = g_rest.y - client_top(window);
    if (window != front_window() || row < 0) return;
    Fl_Widget* const over = control_at(window, true);
    emit(FLTK_EVT_REST, over ? ctrl_id_of(over) : 0, g_rest.x | row << 16);
}

void fltk_show_tip(int x, int y, int w, int h, const char* text) {
    if (g_rest.window && g_rest.window == front_window()) show_tip(x, y + client_top(g_rest.window), w, h, without_mnemonics(text));
}

/* Tells the guest which control the user went to. */
static int g_told_focus = 0;
static void tell_focus(void) {
    int id = 0;
    for (const Fl_Widget* w = Fl::focus(); w && !id; w = w->parent()) id = ctrl_id_of(w);
    if (!id || id == g_told_focus) return;
    g_told_focus = id;
    emit(FLTK_EVT_FOCUS, id, 0);
}

/* A right click on a control is the guest's, as is the menu key. FLTK would press a
   button. Fields open a menu of their own; a list selects the row. */
static int pass_on(int event, Fl_Window* window) {
    static int pressed = 0;
    watch_pointer(event, window);
    if (event == FL_KEYBOARD && menu_key()) {
        const int id = ctrl_id_of(Fl::focus());
        if (id && !as<ZineField>(Fl::focus()) && !as<ZineEditor>(Fl::focus())) {
            emit(FLTK_EVT_CONTEXT, id, -1);
            return 1;
        }
    }
    const bool blocked = Fl::modal() && Fl::modal() != window;
    if ((event != FL_PUSH && event != FL_RELEASE) || Fl::event_button() != FL_RIGHT_MOUSE || blocked) return Fl::handle_(event, window);
    Fl_Widget* const over = control_at(window);
    const int id = over && !as<ZineField>(over) && !as<ZineEditor>(over) && !as<ZineCombo>(over) ? ctrl_id_of(over) : 0;
    const bool clicked = event == FL_RELEASE && id && id == pressed;
    pressed = event == FL_PUSH ? id : 0;
    const int taken = id && !as<ZineList>(over) ? 1 : Fl::handle_(event, window);
    if (clicked) emit(FLTK_EVT_CONTEXT, id, Fl::event_x() | (Fl::event_y() - client_top(window)) << 16);
    return taken;
}
static int guest_dispatch(int event, Fl_Window* window) {
    if (event == FL_KEYBOARD) g_key_sent = false;
    const int taken = pass_on(event, window);
    if (event == FL_PUSH || event == FL_KEYBOARD || event == FL_SHORTCUT) tell_focus();
    return taken;
}
/* The guest's dialogs under it, the lowest first. Their controls are not
   registered: one that is in front again is made anew. */
static ZineDialog* g_behind[8];
static int g_behind_count = 0;

static void drop_behind(int kept) {
    while (g_behind_count > kept) discard(g_behind[--g_behind_count]);
}

static void push_behind(void) {
    for (const Fl_Widget* w = Fl::focus(); w && !g_dialog->focused; w = w->parent()) g_dialog->focused = ctrl_id_of(w);
    int kept = 0;
    for (int i = 0; i < g_ctrl_count; i++) {
        if (g_ctrls[i].widget->parent() != g_dialog) g_ctrls[kept++] = g_ctrls[i];
    }
    g_ctrl_count = kept;
    g_behind[g_behind_count++] = g_dialog;
}

static void delete_dialog(void) {
    if (!g_dialog) return;
    delete_ctrls(g_dialog);
    discard(g_dialog);
    g_dialog = nullptr;
}

/* Of the dialog in front. */
static ZineMenuBar* dialog_bar(void) {
    if (g_dialog && !g_dialog->bar) g_dialog->bar = new_menu_bar(g_dialog);
    return g_dialog ? g_dialog->bar : nullptr;
}

/* Where the client area of `window` starts. */
static int client_top(const Fl_Group* window) {
    if (window == g_window) return bar_h();
    return g_dialog && window == g_dialog ? g_dialog->top() : 0;
}

void fltk_set_layers(const unsigned char* bytes, int count) {
    if (!g_window || count < 0) return;
    std::vector<int> numbers((size_t)count);
    if (count) memcpy(numbers.data(), bytes, (size_t)count * sizeof(int));
    std::vector<ZinePane*>& shown = panes();
    size_t used = 0;
    for (size_t at = 0; at + 9 <= numbers.size();) {
        const int* const layer = &numbers[at];
        const size_t many = std::min((size_t)std::max(layer[8], 0), numbers.size() - at - 9);
        if (used == shown.size()) shown.push_back(new ZinePane());
        ZinePane* const pane = shown[used++];
        g_window->add(pane);
        pane->place(layer, layer + 4);
        const int* const ids = layer + 9;
        for (int i = 0; i < g_ctrl_count; i++) {
            Fl_Widget* const control = g_ctrls[i].widget;
            if (control->window() == g_window && std::find(ids, ids + many, g_ctrls[i].id) != ids + many) pane->add(control);
        }
        at += 9 + many;
    }
    while (shown.size() > used) {
        ZinePane* const pane = shown.back();
        shown.pop_back();
        while (pane->children()) g_window->add(pane->child(0));
        g_window->remove(pane);
        Fl::delete_widget(pane);
    }
    g_window->redraw();
}

void fltk_show_dialog(const char* title, int cx, int cy, int behind) {
    if (g_dialog && behind > g_behind_count && g_behind_count < (int)(sizeof(g_behind) / sizeof(g_behind[0]))) push_behind();
    else delete_dialog();
    g_dialog = new ZineDialog(dlgToPx((float)cx, DLG_SCALE_X), dlgToPx((float)cy, DLG_SCALE_Y), title);
    g_dialog->end();
    g_dialog->guest = true;
    g_dialog->behind = behind;
    if (behind < g_behind_count) g_dialog->replace(g_behind[behind]);
}

static Fl_Widget* make_dialog_control(Fl_Group* parent, int top, const char* cls, int id, int x, int y,
                                      int cx, int cy, unsigned style, unsigned exstyle, const char* text) {
    const int w = dlgToPx((float)cx, DLG_SCALE_X), h = dlgToPx((float)cy, DLG_SCALE_Y);
    return make_control(parent, cls, id, dlgToPx((float)x, DLG_SCALE_X), top + dlgToPx((float)y, DLG_SCALE_Y),
                        w < 1 ? 1 : w, h < 1 ? 1 : h, style, exstyle, text);
}

void fltk_add_dialog_item(const char* cls, int id, int x, int y, int cx, int cy,
                          const char* text, unsigned style, unsigned exstyle) {
    if (!g_dialog) return;
    Fl_Widget* w = make_dialog_control(g_dialog, 0, cls, id, x, y, cx, cy, style, exstyle, text);
    /* BS_DEFPUSHBUTTON (style & 0xF == 1): the Enter key runs it and
       initial focus lands on it, as the web dialog does (WCAG 2.1.1,
       2.4.3). First default wins; the guest marks one. */
    if (strstr(cls, "Button") && (style & 0xF) == 1 && !g_dialog->ok) g_dialog->ok = (ZineButton*)w;
}

void fltk_begin_controls(const char* title, int cx, int cy) {
    if (!g_window) return;
    fltk_statusbar_set_parts(0);
    delete_ctrls(g_window);
    if (title && title[0]) fltk_set_title(title);
    fltk_resize_window(dlgToPx((float)cx, DLG_SCALE_X), dlgToPx((float)cy, DLG_SCALE_Y));
}

void fltk_add_dialog_control(const char* cls, int id, int x, int y, int cx, int cy,
                             const char* text, unsigned style, unsigned exstyle) {
    if (g_window) make_dialog_control(g_window, bar_h(), cls, id, x, y, cx, cy, style, exstyle, text)->redraw();
}

void fltk_size_dialog(int w, int h) {
    if (!g_dialog) return;
    g_dialog->size(w, h + client_top(g_dialog));
    if (g_dialog->bar) g_dialog->bar->size(w, menubar_h);
}

void fltk_finish_dialog(void) {
    if (!g_dialog) return;
    g_dialog->set_modal();
    g_dialog->show();
    g_dialog->redraw();
    drop_behind(g_dialog->behind);
    Fl_Widget* const last = g_dialog->focused ? find_ctrl(g_dialog->focused) : nullptr;
    if (last && last->parent() == g_dialog && last->take_focus()) return;
    /* A modal dialog that never takes focus leaves a keyboard user
       outside it: Tab starts from the main window behind it (WCAG 2.4.3).
       Land on the default button when the guest marked one, else the
       first focusable child, as the web dialog does, until the guest
       names another: fltk_focus_control. */
    if (g_dialog->ok && g_dialog->ok->take_focus()) return;
    for (int i = 0; i < g_dialog->children(); i++) {
        if (g_dialog->child(i)->take_focus()) break;
    }
}

static ZineField* field_of(Fl_Widget* wid) {
    const ZineCombo* const combo = as<ZineCombo>(wid);
    return combo ? combo->field : as<ZineField>(wid);
}

void fltk_focus_control(int id, int select) {
    if (id == 0 && g_window && !g_dialog) Fl::focus(g_window);
    Fl_Widget* const wid = find_ctrl(id);
    g_told_focus = id;
    if (!wid || !wid->take_focus()) return;
    ZineField* const field = field_of(wid);
    if (select && field) field->select_all();
}

void fltk_select_control_text(int id, int start, int end) {
    Fl_Widget* const wid = find_ctrl(id);
    if (ZineEditor* lines = as<ZineEditor>(wid)) lines->select(start, end);
    if (ZineField* field = field_of(wid)) field->insert_position(end, start);
}

void fltk_edit_command(int id, int command) {
    Fl_Widget* const wid = id ? find_ctrl(id) : edit_widget();
    if (ZineEditor* lines = as<ZineEditor>(wid)) lines->run_reported(command);
    if (ZineField* field = field_of(wid)) run_edit_command(field, command);
    if (!id) report_edit_selection(true);
}

void fltk_set_control_limit(int id, int limit) {
    Fl_Widget* const wid = find_ctrl(id);
    if (ZineEditor* lines = as<ZineEditor>(wid)) lines->set_limit(limit);
    if (ZineField* field = field_of(wid)) field->maximum_size(limit);
}

void fltk_close_dialog(int left) {
    if (g_dialog) g_dialog->close();
    delete_dialog();
    drop_behind(left);
}

static void delete_ctrl(CtrlEntry* e) {
    Fl_Group* parent = e->widget->parent();
    ZineDialog* const dialog = as<ZineDialog>(parent);
    if (dialog && dialog->ok == e->widget) dialog->ok = nullptr;
    discard(e->widget);
    memmove(e, e + 1, (size_t)(&g_ctrls[--g_ctrl_count] - e) * sizeof(CtrlEntry));
    parent->redraw();
}

void fltk_add_control(int in_dialog, const char* cls, int id, int x, int y, int w, int h,
                      unsigned style, unsigned exstyle, const char* text) {
    Fl_Group* const parent = in_dialog ? (Fl_Group*)g_dialog : g_window;
    if (!parent) return;
    /* A control made again under its id replaces the first, as on the web. */
    for (int i = 0; i < g_ctrl_count; i++) {
        if (g_ctrls[i].id != id || g_ctrls[i].widget->window() != parent->as_window()) continue;
        delete_ctrl(&g_ctrls[i]);
        break;
    }
    Fl_Widget* const made = make_control(parent, cls, id, x, y + client_top(parent), w, h, style, exstyle, text);
    made->redraw();
    if (in_dialog && id && id == g_dialog->focused) made->take_focus();
}

void fltk_place_control(int id, int x, int y, int w, int h, int visible) {
    Fl_Widget* wid = find_ctrl(id);
    if (!wid) return;
    /* The heights make_control gives them. */
    const ZineCombo* combo = as<ZineCombo>(wid);
    ZineChoice* const choice = combo ? combo->choice : as<ZineChoice>(wid);
    if (choice && h > combo_h) {
        choice->list_h = h - combo_h;
        h = combo_h;
    }
    if (wid->box() == FL_THIN_DOWN_FRAME && wid->h() == 2) h = 2;
    if (wid->box() == FL_THIN_DOWN_FRAME && wid->w() == 2) w = 2;
    if (!as<ZineStatusBar>(wid)) wid->resize(x, y + client_top(wid->window()), w, h);
    if (visible) wid->show();
    else wid->hide();
    wid->parent()->redraw();
}

void fltk_set_control_style(int id, unsigned style) {
    Fl_Widget* const wid = find_ctrl(id);
    if (ZineScrollBar* bar = as<ZineScrollBar>(wid)) bar->set_style(style);
    if (ZineList* list = as<ZineList>(wid)) list->set_style(style);
    ZineField* const field = as<ZineField>(wid);
    ZineEditor* const lines = as<ZineEditor>(wid);
    if (field) {
        field->input_type(style & 0x20 ? FL_SECRET_INPUT : FL_NORMAL_INPUT); /* ES_PASSWORD */
        field->readonly((style & 0x800) != 0); /* ES_READONLY */
    }
    if (lines) lines->read_only = (style & 0x800) != 0;
    if (field || lines) enable_ctrl(wid, wid->active() != 0); /* its color */
    ZineButton* const button = as<ZineButton>(wid);
    if (!button) return;
    button->is_default = (style & 0xF) == 1; /* BS_DEFPUSHBUTTON */
    button->redraw();
    ZineDialog* const dialog = as<ZineDialog>(button->window());
    if (!dialog) return;
    if (button->is_default) dialog->ok = button;
    else if (dialog->ok == button) dialog->ok = nullptr;
}

void fltk_set_scroll(int id, int min, int max, int page, int pos, int disabled) {
    if (ZineScrollBar* bar = as<ZineScrollBar>(find_ctrl(id))) bar->set(min, max, page, pos, disabled != 0);
}

void fltk_set_spin_buddy(int id, int buddy) {
    ZineSpinner* const spin = as<ZineSpinner>(find_ctrl(id));
    if (!spin) return;
    spin->buddy = buddy;
    spin->redraw();
}

void fltk_set_track_steps(int id, int line, int page, int ticks) {
    if (ZineTrackbar* bar = as<ZineTrackbar>(find_ctrl(id))) bar->set_steps(line, page, ticks);
}

void fltk_remove_control(int id) {
    if (CtrlEntry* e = find_ctrl_entry(id)) delete_ctrl(e);
}

void fltk_set_control_pictures(int id, int w, int h, const unsigned char* rgb, int len, const char* text) {
    Fl_Widget* const wid = find_ctrl(id);
    if (ZineButton* button = as<ZineButton>(wid)) button->pictures = new_pictures(w, h, rgb, len, text);
    if (ZineText* box = as<ZineText>(wid)) { /* a static is as large as its picture */
        const int edge = Fl::box_dx(box->box());
        box->pictures = new_pictures(w, h, rgb, len, text);
        box->resize(box->x(), box->y(), w + 2 * edge, h + 2 * edge);
        box->parent()->redraw();
    }
    if (wid) wid->redraw();
}

void fltk_set_toolbar(int id, const fltk_toolbar* from) {
    ZineToolbar* const bar = as<ZineToolbar>(find_ctrl(id));
    if (!bar || from->w <= 0 || from->h <= 0 || from->count < 0) return;
    const size_t size = (size_t)from->w * (size_t)from->h * 4;
    const char* text = from->texts;
    bar->item_h = from->item_h;
    bar->flat = from->flat;
    bar->beside = from->beside;
    bar->items.resize((size_t)from->count);
    for (size_t i = 0; i < bar->items.size(); i++) {
        ZineToolbar::Item& item = bar->items[i];
        int shape[4];
        memcpy(shape, from->buttons + i * sizeof(shape), sizeof(shape));
        item.left = shape[0];
        item.width = shape[1];
        item.command = shape[2];
        item.flags = shape[3];
        const size_t length = strcspn(text, "\n");
        item.text.assign(text, length);
        text += length + (text[length] ? 1 : 0);
        item.picture.reset();
        if (item.flags & FLTK_TOOL_NO_PICTURE) continue;
        unsigned char* const pixels = new unsigned char[size];
        memcpy(pixels, from->pictures + i * size, size);
        item.picture = std::make_shared<Fl_RGB_Image>(pixels, from->w, from->h, 4);
        item.picture->alloc_array = 1;
    }
    bar->let_go();
}

void fltk_set_control_selection(int id, int index) {
    Fl_Widget* wid = find_ctrl(id);
    if (ZineList* list = as<ZineList>(wid)) list->select_item(index);
    if (ZineChoice* choice = as<ZineChoice>(wid)) choice->value(index);
    if (ZineCombo* combo = as<ZineCombo>(wid)) combo->select(index);
    ZineTabs* const tabs = as<ZineTabs>(wid);
    if (tabs && index >= -1 && index < (int)tabs->tabs.size()) tabs->choose(index);
    if (wid) wid->redraw();
}

/* ─────────────────────────────── clipboard + icon */

void fltk_set_clipboard(const char* text) {
    if (text) Fl::copy(text, (int)strlen(text), 1);
}

class ClipboardReader : public Fl_Widget {
public:
    ClipboardReader() : Fl_Widget(0, 0, 0, 0) {}
    ~ClipboardReader() override;
    int handle(int event) override {
        if (event != FL_PASTE) return 0;
        g_cb.clipboard(Fl::event_text());
        return 1;
    }

protected:
    void draw() override {}
};
ClipboardReader::~ClipboardReader() {}

void fltk_read_clipboard(void) {
    static ClipboardReader* const reader = new ClipboardReader;
    Fl::paste(*reader, 1);
}

static void report_clipboard(int source, void*) {
    if (source == 1) emit(FLTK_EVT_CLIPBOARD, Fl::clipboard_contains(Fl::clipboard_plain_text), 0);
}

static size_t le32(const unsigned char* at) { return at[0] | (size_t)at[1] << 8 | (size_t)at[2] << 16 | (size_t)at[3] << 24; }

/* The image of an .ico file that has one. FLTK reads the pixels but leaves out the
   mask of most icons with less than 32 bits, whose clear parts then are black. */
static Fl_RGB_Image* new_program_icon(const unsigned char* ico, size_t len) {
    const Fl_ICO_Image read("icon", -1, ico, len);
    if (read.fail()) return nullptr;
    const size_t w = (size_t)read.w(), h = (size_t)read.h(), depth = (size_t)read.d();
    const unsigned char* pixel = (const unsigned char*)read.data()[0];
    unsigned char* rgba = new unsigned char[w * h * 4];
    for (size_t i = 0; i < w * h; i++, pixel += depth) {
        memcpy(rgba + i * 4, pixel, 3);
        rgba[i * 4 + 3] = depth == 4 ? pixel[3] : 255;
    }
    /* ICONDIR and one entry, then BITMAPINFOHEADER, colors, pixels, mask. */
    const size_t header = 22, info = 40;
    if (len > header + info && le32(ico + header) == info && ico[header + 14] < 32) {
        const size_t bits = ico[header + 14], used = le32(ico + header + 32), colors = used || bits > 8 ? used : (size_t)1 << bits;
        const size_t row = (w + 31) / 32 * 4, at = header + info + colors * 4 + (w * bits + 31) / 32 * 4 * h;
        if (colors <= 256 && at + row * h <= len)
            for (size_t i = 0; i < w * h; i++) {
                const size_t x = i % w, line = h - 1 - i / w; /* the last row comes first */
                rgba[i * 4 + 3] = ico[at + line * row + x / 8] >> (7 - x % 8) & 1 ? 0 : 255;
            }
    }
    Fl_RGB_Image* icon = new Fl_RGB_Image(rgba, (int)w, (int)h, 4);
    icon->alloc_array = 1;
    return icon;
}

void fltk_set_icon(const unsigned char* ico, int len) {
    const std::unique_ptr<Fl_RGB_Image> img(new_program_icon(ico, (size_t)len));
    if (!g_window || !img) return;
    g_window->icon(img.get()); /* keeps a copy */
    /* A static that shows it goes on showing the old one, so that one stays. */
    g_app_icon = (Fl_RGB_Image*)img->copy(img->w() > icon_size ? icon_size : img->w(), img->h() > icon_size ? icon_size : img->h());
}

/* ─────────────────────────────── file dialog */

/* The system image list, see fltk_set_file_icons. */
enum { kFolderIcon = 2, kOpenFolderIcon = 3, kDesktopIcon = 21, kDocumentsIcon, kComputerIcon, kBackIcon, kUpIcon, kNewFolderIcon, kViewIcon, kIconCount };
static const unsigned char* g_file_icons[2] = {nullptr, nullptr};

/* An icon of 16 or 32 pixels, or a small one as it looks selected or disabled. It lives as
   long as the program. */
enum IconLook { kSmallIcon, kLargeIcon, kSelectedIcon, kDisabledIcon };
static Fl_RGB_Image* file_icon(int which, IconLook look = kSmallIcon) {
    static Fl_RGB_Image* made[4][kIconCount];
    if (which < 0 || which >= kIconCount) return nullptr;
    Fl_RGB_Image*& icon = made[look][which];
    const int large = look == kLargeIcon, side = large ? icon_size : 16;
    if (icon || !g_file_icons[large]) return icon;
    icon = new Fl_RGB_Image(g_file_icons[large] + which * side * side * 4, side, side, 4);
    if (look == kSmallIcon || look == kLargeIcon) return icon;
    icon = (Fl_RGB_Image*)icon->copy();
    if (look == kSelectedIcon) {
        icon->color_average(sys_sel, 0.5f);
    } else {
        icon->desaturate();
        icon->color_average(sys_face, 0.5f);
    }
    return icon;
}

struct FileRow {
    std::string name, path, type;
    int icon;
    bool folder;
    uint64_t size;
    int64_t modified;
};
static std::vector<FileRow>* g_listed = nullptr; /* what fltk_add_file adds to */

/* A folder in "Look in:", below another at a level less. */
struct Place { std::string name, path; int icon, level; };

static const int place_h = 17;
static void draw_place(const char* text, int picture, int x, int y, int w, int h, bool selected) {
    if (Fl_RGB_Image* icon = file_icon(picture, selected ? kSelectedIcon : kSmallIcon)) icon->draw(x, y + (h - 16) / 2);
    fl_font(FL_HELVETICA, font_size);
    const int text_w = std::min((int)fl_width(text) + 5, w - 18);
    if (selected) fl_rectf(x + 18, y, text_w, h, sys_sel);
    draw_text(text, x + 20, y, w - 20, h, FL_ALIGN_LEFT, selected ? sys_sel_text : sys_window_text);
}
/* "Look in:", the open folder among the places it can be reached from. */
class ZineLookIn : public ZineChoice {
public:
    std::vector<Place> places;

    ZineLookIn(int x, int y, int w, int h) : ZineChoice(x, y, w, h) {}
    ~ZineLookIn() override;
    void show_places(int current) {
        std::vector<Entry> shown;
        for (const Place& place : places) shown.emplace_back(place.name, place.icon, place.level);
        take(std::move(shown));
        value(current);
    }
    int entry_h() const override { return place_h; }
    void draw_row(int entry, int x, int y, int w, int h, bool marked) const override {
        const Entry& place = entries[(size_t)entry];
        const int indent = place.level * place_indent + 3;
        draw_place(place.text.c_str(), place.icon, x + indent, y, w - indent, h, marked);
    }

protected:
    void draw_chosen(int x, int y, int w, int h, bool focused) const override {
        if (value() < 0) return;
        const Entry& place = entries[(size_t)value()];
        draw_place(place.text.c_str(), place.icon, x, y, w, h, focused);
        fl_font(FL_HELVETICA, font_size);
        if (focused) draw_focus_dots(x + 18, y, std::min((int)fl_width(place.text.c_str()) + 5, w - 18), h, sys_sel_focus);
    }
};
ZineLookIn::~ZineLookIn() = default;

/* The files with small icons in columns, from the top down. */
class ZineFiles : public Fl_Group {
public:
    const std::vector<FileRow>& rows;
    int chosen = -1;

    ZineFiles(int x, int y, int w, int h, const std::vector<FileRow>& files);
    ~ZineFiles() override;
    int handle(int event) override;
    /* After a change of the rows. */
    void lay_out();
    void choose(int row);
    /* Opens a field over the name of the chosen row. */
    void rename();
    void end_rename(bool keep);

protected:
    void draw() override;

private:
    class NameField : public ZineField {
    public:
        NameField() : ZineField(0, 0, 0, 0, FL_BORDER_BOX) {}
        ~NameField() override;
        int handle(int event) override;
        /* As wide as its text, inside the list. */
        void fit();
    };
    static const int row_h = 17, text_x = 22;
    Fl_Scrollbar bar;
    NameField* field = nullptr;
    int column_w = 1, name_w = 0;
    int high() const { return h() - 4 - (bar.visible() ? bar.h() : 0); }
    int in_column() const { return std::max(high() / row_h, 1); }
    int in_view() const { return std::max((w() - 4) / column_w, 1); }
    int left_of(int row) const { return x() + 2 + (row / in_column() - bar.value()) * column_w; }
    int top_of(int row) const { return y() + 2 + row % in_column() * row_h; }
    int row_at_pointer() const;
    int row_of_key() const;
    void pick(int row);
};
ZineFiles::~ZineFiles() = default;
ZineFiles::NameField::~NameField() = default;

/* The files with their sizes and dates. */
class ZineFileTable : public ZineList {
public:
    ZineFileTable(int x, int y, int w, int h) : ZineList(x, y, w, h, kView, 1 | 4 | 8) {} /* LVS_REPORT, LVS_SINGLESEL, LVS_SHOWSELALWAYS */
    ~ZineFileTable() override;

protected:
    void report(int event, int detail) override;
};
ZineFileTable::~ZineFileTable() = default;

class ZineFileTools : public ZineToolbar {
public:
    enum { kBack, kUpward, kNew, kView };
    ZineFileTools(int x, int y);
    ~ZineFileTools() override;
    void enable(int tool, bool enabled);

protected:
    void pick(int index, bool on_arrow) override;
};
ZineFileTools::~ZineFileTools() = default;

/* A place in the bar beside the files: an icon over its name. */
class ZinePlace : public Fl_Button {
public:
    const std::string path;
    ZinePlace(int x, int y, int w, int h, const char* label, const char* folder, int icon) : Fl_Button(x, y, w, h, label), path(folder) {
        era_text(this);
        image(file_icon(icon, kLargeIcon));
    }
    ~ZinePlace() override;
    int handle(int event) override;

protected:
    void draw() override;

private:
    bool hovered = false;
};
ZinePlace::~ZinePlace() = default;
int ZinePlace::handle(int event) {
    if (event == FL_ENTER || event == FL_LEAVE) {
        hovered = event == FL_ENTER;
        redraw();
    }
    return Fl_Button::handle(event);
}

static const Fl_Color places_ground = 0x70707000; /* white on it reads better than on #808080 */

enum { kOpenReadOnly = 1, kAskReplace = 2, kHideReadOnly = 4, kPathMustExist = 0x800, kFileMustExist = 0x1000, kAskCreate = 0x2000 }; /* OFN_* */

class ZineFileDialog : public ZineDialog {
public:
    explicit ZineFileDialog(const fltk_file_dialog& request);
    ~ZineFileDialog() override;
    int handle(int event) override;
    /* Shows a folder; the user can go back from it with `remember`. */
    bool go(const std::string& to, bool remember = true);
    void go_back();
    void go_up();
    void add_folder();
    bool rename(int row, const char* name);
    void choose_view(int x, int y);
    void row_chosen(int row);
    void row_opened();
    void type_chosen();
    void sort_by(int column);
    void refresh() { go(folder, false); }
    void confirm();
    ZineField* first() const { return name->field; }

private:
    ZineLookIn* look_in;
    ZineFileTools* tools;
    std::vector<ZinePlace*> places;
    ZineFiles* files;
    ZineFileTable* table;
    ZineCombo* name;
    ZineChoice* type;
    ZineCheck* read_only = nullptr;
    std::vector<FileRow> rows;
    std::vector<Place> roots;
    std::vector<std::string> patterns, visited;
    std::string folder, typed_pattern;
    const std::string extension;
    const unsigned flags;
    const bool saves;
    int sorted_by = 0;
    bool backward = false;

    void add_place(const char* label, const char* path, int icon);
    void show_folder();
    void show_rows();
    int chosen() const { return files->visible() ? files->chosen : table->value() - 1; }
    std::string path_of(const FileRow& row) const {
        return !row.path.empty() ? row.path : folder + (folder.back() == '\\' ? "" : "\\") + row.name;
    }
    int say(const std::string& text, bool ask = false);
};
ZineFileDialog::~ZineFileDialog() = default;
static ZineFileDialog* file_dialog_of(Fl_Widget* w) { return (ZineFileDialog*)w->window(); }

void ZinePlace::draw() {
    const bool open = value() != 0;
    fl_rectf(x(), y(), w(), h(), places_ground);
    if (open) draw_frame(x(), y(), w(), h(), sys_dk_shadow, sys_hilight);
    else if (hovered) draw_frame(x(), y(), w(), h(), sys_hilight, sys_dk_shadow);
    const int shift = open ? 1 : 0;
    if (image()) image()->draw(x() + (w() - icon_size) / 2 + shift, y() + 2 + shift);
    draw_text(label(), x() + shift, y() + 36 + shift, w(), line_h, FL_ALIGN_CENTER, sys_hilight);
    if (Fl::focus() == this) draw_focus_dots(x() + 2, y() + 2, w() - 4, h() - 4, sys_hilight);
}

ZineFileTools::ZineFileTools(int x, int y) : ZineToolbar(x, y, 3 * 23 + 32, 22) {
    tooltip("Folder tools");
    item_h = 22;
    for (int i = kBack; i <= kView; i++) items.push_back({i * 23, i == kView ? 32 : 23, i, i == kView ? FLTK_TOOL_ARROW | FLTK_TOOL_DROPS : 0, nullptr, {}});
    for (int i = kBack; i <= kView; i++) enable(i, true);
}
void ZineFileTools::enable(int tool, bool enabled) {
    Item& item = items[(size_t)tool];
    item.flags = enabled ? item.flags & ~FLTK_TOOL_DISABLED : item.flags | FLTK_TOOL_DISABLED;
    /* The picture belongs to file_icon(). */
    item.picture = std::shared_ptr<Fl_RGB_Image>(file_icon(kBackIcon + tool, enabled ? kSmallIcon : kDisabledIcon), [](Fl_RGB_Image*) {});
    redraw();
}
static bool show_file_tip(void) {
    static const char* const tips[] = {"Go To Last Folder Visited", "Up One Level", "Create New Folder", "View Menu"};
    const ZineFileTools* const tools = as<ZineFileTools>(Fl::belowmouse());
    const int at = tools ? tools->item_at_pointer() : -1;
    if (at >= 0) show_tip(tools->x() + tools->items[(size_t)at].left, tools->top(), tools->items[(size_t)at].width, tools->item_h, tips[at]);
    return tools;
}
void ZineFileTools::pick(int index, bool) {
    ZineFileDialog* const dialog = file_dialog_of(this);
    if (index == kBack) dialog->go_back();
    if (index == kUpward) dialog->go_up();
    if (index == kNew) dialog->add_folder();
    if (index != kView) return;
    dialog->choose_view(x() + items[kView].left, y() + h());
    let_go();
}

void ZineFileTable::report(int event, int detail) {
    if (event == FLTK_EVT_ROW_OPEN) file_dialog_of(this)->row_opened();
    if (event == FLTK_EVT_COLUMN_CLICK) file_dialog_of(this)->sort_by(detail);
}

ZineFiles::ZineFiles(int x, int y, int w, int h, const std::vector<FileRow>& files)
    : Fl_Group(x, y, w, h), rows(files), bar(x + 2, y + h - 2 - scrollbar_w, w - 4, scrollbar_w) {
    end();
    box(FL_DOWN_BOX);
    color(sys_window);
    tooltip("Files");
    era_scrollbar(bar);
    bar.type(FL_HORIZONTAL);
    bar.callback([](Fl_Widget* b, void*) { b->parent()->redraw(); });
    bar.hide();
}
void ZineFiles::lay_out() {
    end_rename(false);
    fl_font(FL_HELVETICA, font_size);
    name_w = 0;
    for (const FileRow& row : rows) name_w = std::max(name_w, (int)fl_width(row.name.c_str()) + 1);
    column_w = std::min(text_x + name_w + 12, w() - 4);
    bar.hide();
    const int count = (int)rows.size();
    if ((count + in_column() - 1) / in_column() * column_w > w() - 4) bar.show();
    bar.value(0, in_view(), 0, (count + in_column() - 1) / in_column());
    bar.linesize(1);
    chosen = -1;
    redraw();
}
void ZineFiles::choose(int row) {
    chosen = row < (int)rows.size() ? row : -1;
    redraw();
    if (chosen < 0 || !bar.visible()) return;
    const int column = chosen / in_column(), last = (int)bar.maximum();
    int first = bar.value();
    if (column < first) first = column;
    if (column >= first + in_view()) first = column - in_view() + 1;
    bar.value(first, in_view(), 0, std::max(last, 1));
}
void ZineFiles::pick(int row) {
    choose(row);
    file_dialog_of(this)->row_chosen(row);
}
int ZineFiles::row_at_pointer() const {
    const int across = Fl::event_x() - x() - 2, down = Fl::event_y() - y() - 2;
    if (across < 0 || across >= w() - 4 || down < 0 || down >= in_column() * row_h) return -1;
    const int row = (across / column_w + bar.value()) * in_column() + down / row_h;
    if (row >= (int)rows.size()) return -1;
    fl_font(FL_HELVETICA, font_size);
    return across % column_w < text_x + (int)fl_width(rows[(size_t)row].name.c_str()) + 3 ? row : -1;
}
int ZineFiles::row_of_key() const {
    const int count = (int)rows.size(), page = in_column() * in_view();
    int to = -1;
    switch (Fl::event_key()) {
        case FL_Up: to = chosen - 1; break;
        case FL_Down: to = chosen + 1; break;
        case FL_Left: to = chosen - in_column(); break;
        case FL_Right: to = chosen + in_column(); break;
        case FL_Home: to = 0; break;
        case FL_End: to = count - 1; break;
        case FL_Page_Up: to = std::max(chosen - page, 0); break;
        case FL_Page_Down: to = std::min(chosen + page, count - 1); break;
        default:
            for (int i = 1; i <= count; i++)
                if (starts_as_typed(rows[(size_t)((chosen + i) % count)].name.c_str())) return (chosen + i) % count;
            return -1;
    }
    return to < 0 || to >= count ? std::max(chosen, count ? 0 : -1) : to;
}
int ZineFiles::handle(int event) {
    if ((field && Fl::event_inside(field)) || (bar.visible() && Fl::event_inside(&bar))) {
        if (event == FL_PUSH || event == FL_MOVE || event == FL_ENTER) return Fl_Group::handle(event);
    }
    switch (event) {
        case FL_FOCUS:
        case FL_UNFOCUS:
            redraw();
            return 1;
        case FL_PUSH: {
            const int row = row_at_pointer();
            take_focus();
            if (row != chosen) pick(row);
            else if (row >= 0 && Fl::event_clicks() && Fl::event_button() == FL_LEFT_MOUSE) file_dialog_of(this)->row_opened();
            return 1;
        }
        case FL_MOUSEWHEEL:
            if (bar.visible()) {
                bar.value(std::max(std::min(bar.value() + Fl::event_dy() + Fl::event_dx(), (int)bar.maximum()), 0));
                redraw();
            }
            return 1;
        case FL_KEYBOARD: {
            if (Fl::focus() != this) return Fl_Group::handle(event);
            if (Fl::event_key() == FL_F + 2) return rename(), 1;
            const int row = row_of_key();
            if (row >= 0 && row != chosen) pick(row);
            return row >= 0;
        }
        default:
            return Fl_Group::handle(event);
    }
}
void ZineFiles::rename() {
    if (chosen < 0 || !rows[(size_t)chosen].path.empty()) return;
    end_rename(false);
    begin();
    field = new NameField();
    end();
    field->tooltip("New name");
    field->resize(left_of(chosen) + text_x - 3, top_of(chosen), 0, row_h);
    field->value(rows[(size_t)chosen].name.c_str());
    field->fit();
    field->take_focus();
    field->select_all();
    redraw();
}
void ZineFiles::end_rename(bool keep) {
    if (!field) return;
    NameField* const done = field;
    field = nullptr;
    const std::string text = done->value();
    const int row = chosen;
    remove(done);
    Fl::delete_widget(done);
    redraw();
    if (keep && row >= 0 && text != rows[(size_t)row].name) file_dialog_of(this)->rename(row, text.c_str());
}
void ZineFiles::NameField::fit() {
    fl_font(textfont(), textsize());
    const Fl_Widget* const list = parent();
    size(std::min((int)fl_width(value()) + 14, list->x() + list->w() - 2 - x()), h());
    parent()->redraw();
}
int ZineFiles::NameField::handle(int event) {
    ZineFiles* const files = (ZineFiles*)parent();
    const int key = event == FL_KEYBOARD ? Fl::event_key() : 0;
    if (event == FL_UNFOCUS || key == FL_Enter || key == FL_KP_Enter || key == FL_Escape) {
        const int done = ZineField::handle(event);
        if (files && files->field == this) {
            if (key) files->take_focus(); /* ends it by FL_UNFOCUS but for Escape */
            files->end_rename(key != FL_Escape);
        }
        return key ? 1 : done;
    }
    const int taken = ZineField::handle(event);
    if (key) fit();
    return taken;
}
void ZineFiles::draw() {
    draw_box();
    const bool focused = Fl::focus() == this;
    fl_push_clip(x() + 2, y() + 2, w() - 4, high());
    fl_font(FL_HELVETICA, font_size);
    for (int row = bar.value() * in_column(); row < (int)rows.size() && left_of(row) < x() + w(); row++) {
        const FileRow& file = rows[(size_t)row];
        const int left = left_of(row), top = top_of(row), mark_w = std::min((int)fl_width(file.name.c_str()) + 5, column_w - text_x + 2);
        const bool marked = row == chosen;
        if (Fl_RGB_Image* icon = file_icon(file.icon, marked && focused ? kSelectedIcon : kSmallIcon)) icon->draw(left + 2, top);
        if (marked) fl_rectf(left + text_x - 2, top, mark_w, row_h, focused ? sys_sel : sys_face);
        draw_text(fit_text(file.name, column_w - text_x - 2).c_str(), left + text_x, top, column_w - text_x, row_h, FL_ALIGN_LEFT, marked && focused ? sys_sel_text : sys_window_text);
        if (marked && focused) draw_focus_dots(left + text_x - 2, top, mark_w, row_h, sys_sel_focus);
    }
    fl_pop_clip();
    if (bar.visible()) {
        draw_child(bar);
        draw_scroll_arrows(bar);
    }
    if (field) draw_child(*field);
}

static std::vector<std::string>* g_file_names = nullptr; /* chosen before, the last first */
static bool g_file_details = false;

ZineFileDialog::ZineFileDialog(const fltk_file_dialog& request)
    : ZineDialog(557, request.flags & kHideReadOnly || request.is_save ? 349 : 371, request.title[0] ? request.title : request.is_save ? "Save As" : "Open"),
      extension(request.extension), flags(request.flags), saves(request.is_save != 0) {
    const int side = 106, field = 177, right = w() - dialog_margin, names = 287, types = names + 28;
    add_field_caption(dialog_margin, 12, 44, saves ? "Save &in:" : "Look &in:");
    look_in = new ZineLookIn(58, 12, 387, combo_h);
    look_in->tooltip(saves ? "Save in" : "Look in");
    look_in->callback([](Fl_Widget* w, void*) {
        ZineLookIn* const list = (ZineLookIn*)w;
        const std::string path = list->places[(size_t)list->value()].path;
        file_dialog_of(w)->go(path);
    });
    tools = new ZineFileTools(450, 12);

    ZineText* const ground = new ZineText(FL_DOWN_BOX, dialog_margin, 40, 90, h() - 40 - 12, "", 0);
    ground->color(places_ground);
    add_place("Desktop", "C:\\Desktop", kDesktopIcon);
    add_place("My Documents", "C:\\My Documents", kDocumentsIcon);
    add_place("My Computer", "", kComputerIcon);
    std::vector<FileRow> drives;
    g_listed = &drives;
    g_cb.list_folder("", "");
    g_listed = nullptr;
    for (const FileRow& drive : drives) roots.push_back({drive.name, drive.path, drive.icon, 1});

    files = new ZineFiles(side, 40, right - side, 240, rows);
    table = new ZineFileTable(side, 40, right - side, 240);
    table->tooltip("Files");
    if (g_file_icons[0]) table->set_pictures(false, 16, 16, g_file_icons[0], kIconCount * 16 * 16 * 4);
    table->set_columns({{"Name", 146, FL_ALIGN_LEFT}, {"Size", 60, FL_ALIGN_RIGHT}, {"Type", 94, FL_ALIGN_LEFT}, {"Modified", 120, FL_ALIGN_LEFT}}, false, false);
    table->callback([](Fl_Widget* w, void*) { file_dialog_of(w)->row_chosen(((ZineFileTable*)w)->value() - 1); });
    if (g_file_details) files->hide();
    else table->hide();

    add_field_caption(side, names, field - side, "File &name:");
    name = new ZineCombo(field, names, 285, edit_h, false);
    name->field->tooltip("File name");
    name->field->value(request.name);
    std::vector<ZineChoice::Entry> entries;
    if (g_file_names) for (const std::string& before : *g_file_names) entries.emplace_back(before);
    name->choice->take(std::move(entries));
    add_field_caption(side, types, field - side, saves ? "Save as &type:" : "Files of &type:");
    type = new ZineChoice(field, types, 285, edit_h);
    type->tooltip(saves ? "Save as type" : "Files of type");
    entries.clear();
    for (const char* at = request.filters; *at;) {
        entries.emplace_back(at);
        at += strlen(at) + 1;
        patterns.push_back(at);
        at += patterns.back().size() + 1;
    }
    type->take(std::move(entries));
    if (!patterns.empty()) type->value(request.filter > 0 && request.filter <= (int)patterns.size() ? request.filter - 1 : 0);
    type->callback([](Fl_Widget* w, void*) { file_dialog_of(w)->type_chosen(); });
    if (!saves && !(flags & kHideReadOnly)) read_only = add_check(field, types + 28, 160, "Open as &read-only", (flags & kOpenReadOnly) != 0);

    add_confirm_cancel(this, right - button_w, names - 1, 0, types - names + 1, saves ? "&Save" : "&Open", [](Fl_Widget* b, void*) { file_dialog_of(b)->confirm(); });

    char start[FLTK_PATH_SIZE];
    if (g_cb.find_file(request.folder, ".", start) != FLTK_FILE_FOLDER || !go(start, false)) {
        for (const char* other : {"C:\\Desktop", "C:\\", "Z:\\"}) if (g_cb.find_file("", other, start) == FLTK_FILE_FOLDER && go(start, false)) return;
        go("", false);
    }
}

void ZineFileDialog::add_place(const char* label, const char* path, int icon) {
    char full[FLTK_PATH_SIZE];
    if (path[0] && g_cb.find_file("", path, full) != FLTK_FILE_FOLDER) return;
    places.push_back(new ZinePlace(dialog_margin + 2, 42 + 52 * (int)places.size(), 86, 52, label, path, icon));
    places.back()->callback([](Fl_Widget* w, void*) { file_dialog_of(w)->go(((ZinePlace*)w)->path); });
    if (path[0]) roots.push_back({label, path, icon, 0});
}

/* A message as the common dialogs have it; true for OK or Yes. */
int ZineFileDialog::say(const std::string& text, bool ask) {
    static const char* const answers[] = {"&Yes", "&No"};
    static const char* const ok_only[] = {"OK"};
    fltk_message_box_icon(0x30); /* MB_ICONWARNING */
    return fltk_message_box(label(), text.c_str(), ask ? answers : ok_only, ask ? 2 : 1, ask ? 1 : 0, ask ? 1 : 0) == 0;
}

bool ZineFileDialog::go(const std::string& to, bool remember) {
    std::vector<FileRow> found;
    const std::string pattern = !typed_pattern.empty() ? typed_pattern : type->value() >= 0 ? patterns[(size_t)type->value()] : "";
    g_listed = &found;
    const int listed = g_cb.list_folder(to.c_str(), pattern.c_str());
    g_listed = nullptr;
    if (!listed) {
        if (shown()) say(to + " is not accessible.");
        if (shown()) show_folder();
        return false;
    }
    if (remember && to != folder) visited.push_back(folder);
    folder = to;
    rows.swap(found);
    show_folder();
    show_rows();
    return true;
}

static bool is_pattern(const char* name) { return strpbrk(name, "*?") != nullptr; }

/* Whether `path` is `folder` or in it. */
static bool is_within(const std::string& path, const std::string& folder) {
    const size_t len = folder.size() - (folder.back() == '\\');
    return strncasecmp(path.c_str(), folder.c_str(), len) == 0 && (path.size() == len || path[len] == '\\');
}

void ZineFileDialog::show_folder() {
    std::vector<Place>& all = look_in->places;
    all.clear();
    size_t root = roots.size();
    for (size_t i = roots.size(); i--;)
        if (!folder.empty() && is_within(folder, roots[i].path) && (root == roots.size() || roots[i].path.size() >= roots[root].path.size())) root = i;
    int current = -1;
    const auto add = [&](const Place& place) { all.push_back(place); };
    const auto add_root = [&](size_t i) {
        add(roots[i]);
        if (i != root) return;
        current = (int)all.size() - 1;
        /* The folders on the way to the open one. */
        size_t at = roots[i].path.size() - (roots[i].path.back() == '\\');
        for (int level = roots[i].level + 1; at + 1 < folder.size(); level++) {
            const size_t end = std::min(folder.find('\\', at + 1), folder.size());
            add({folder.substr(at + 1, end - at - 1), folder.substr(0, end), end == folder.size() ? kOpenFolderIcon : kFolderIcon, level});
            current = (int)all.size() - 1;
            at = end;
        }
    };
    for (size_t i = 0; i < roots.size(); i++) if (!roots[i].level) add_root(i);
    if (folder.empty()) current = (int)all.size();
    add({"My Computer", "", kComputerIcon, 0});
    for (size_t i = 0; i < roots.size(); i++) if (roots[i].level) add_root(i);
    look_in->show_places(current);
    for (ZinePlace* place : places) {
        place->value(strcasecmp(place->path.c_str(), folder.c_str()) == 0);
        place->redraw();
    }
    tools->enable(ZineFileTools::kBack, !visited.empty());
    tools->enable(ZineFileTools::kUpward, !folder.empty());
    tools->enable(ZineFileTools::kNew, !folder.empty());
}

/* As the shell writes them: "12 KB", "12/28/2026 2:15 AM". */
static std::string size_text(uint64_t bytes) {
    std::string digits = std::to_string((bytes + 1023) / 1024);
    for (size_t at = digits.size(); at > 3;) digits.insert(at -= 3, ",");
    return digits + " KB";
}
static std::string date_text(int64_t seconds) {
    const time_t when = (time_t)seconds;
    struct tm local;
    if (!localtime_r(&when, &local)) return "";
    char text[48];
    snprintf(text, sizeof(text), "%d/%d/%d %d:%02d %s", local.tm_mon + 1, local.tm_mday, local.tm_year + 1900, local.tm_hour % 12 ? local.tm_hour % 12 : 12,
             local.tm_min, local.tm_hour < 12 ? "AM" : "PM");
    return text;
}

void ZineFileDialog::show_rows() {
    const int by = sorted_by;
    std::stable_sort(rows.begin(), rows.end(), [this, by](const FileRow& one, const FileRow& two) {
        if (one.folder != two.folder) return one.folder;
        const FileRow &a = backward ? two : one, &b = backward ? one : two;
        if (by == 1 && a.size != b.size) return a.size < b.size;
        if (by == 2 && a.type != b.type) return strcasecmp(a.type.c_str(), b.type.c_str()) < 0;
        if (by == 3 && a.modified != b.modified) return a.modified < b.modified;
        return !by && strcasecmp(a.name.c_str(), b.name.c_str()) < 0;
    });
    files->lay_out();
    table->remove_all();
    RowShape shape = {0, 0, 0, {0, -1}, 0};
    std::vector<unsigned char> shapes;
    for (const FileRow& row : rows) {
        const std::string dated = row.modified ? date_text(row.modified) : "";
        table->add((row.name + "\t" + (row.folder ? "" : size_text(row.size)) + "\t" + row.type + "\t" + dated).c_str());
        shape.images[0] = (short)row.icon;
        const unsigned char* const bytes = (const unsigned char*)&shape;
        shapes.insert(shapes.end(), bytes, bytes + sizeof(shape));
    }
    table->shape_rows(shapes.data(), (int)rows.size());
    table->redraw();
}

void ZineFileDialog::sort_by(int column) {
    backward = column == sorted_by && !backward;
    sorted_by = column;
    show_rows();
}

void ZineFileDialog::go_back() {
    if (visited.empty()) return;
    const std::string to = visited.back();
    visited.pop_back();
    go(to, false);
}
/* From a drive to My Computer. */
void ZineFileDialog::go_up() {
    if (folder.empty()) return;
    const size_t end = folder.find_last_of('\\');
    if (folder.size() == 3) go("");
    else go(folder.substr(0, end < 3 ? 3 : end));
}

void ZineFileDialog::add_folder() {
    std::string made = "New Folder";
    for (int i = 2; !g_cb.put_file(folder.c_str(), "", made.c_str()); i++) {
        char path[FLTK_PATH_SIZE];
        if (i > 99 || g_cb.find_file(folder.c_str(), made.c_str(), path) < FLTK_FILE_FILE) {
            say("Unable to create the folder '" + made + "'.");
            return;
        }
        made = "New Folder (" + std::to_string(i) + ")";
    }
    if (!files->visible()) {
        table->hide();
        files->show();
        g_file_details = false;
    }
    refresh();
    for (size_t i = 0; i < rows.size(); i++) if (rows[i].folder && rows[i].name == made) files->choose((int)i);
    files->take_focus();
    files->rename();
}

bool ZineFileDialog::rename(int row, const char* to) {
    if (!g_cb.put_file(folder.c_str(), rows[(size_t)row].name.c_str(), to)) {
        say("Cannot rename " + rows[(size_t)row].name + ".");
        return false;
    }
    const std::string renamed = to;
    if (rows[(size_t)row].name == name->field->value()) name->field->value(to);
    refresh();
    for (size_t i = 0; i < rows.size(); i++) if (rows[i].name == renamed) files->choose((int)i);
    return true;
}

void ZineFileDialog::choose_view(int x, int y) {
    fltk_menu_item("&List", 1, g_file_details ? 0 : FLTK_MENU_CHECKED);
    fltk_menu_item("&Details", 2, g_file_details ? FLTK_MENU_CHECKED : 0);
    const int view = popup_menu(this, x, y), row = chosen();
    if (!view) return;
    g_file_details = view == 2;
    if (g_file_details) {
        files->end_rename(false);
        files->hide();
        table->show();
        table->select_row(row + 1);
    } else {
        table->hide();
        files->show();
        files->choose(row);
    }
    redraw();
}

void ZineFileDialog::row_chosen(int row) {
    if (row < 0 || row >= (int)rows.size() || rows[(size_t)row].folder) return;
    name->field->value(rows[(size_t)row].name.c_str());
}
void ZineFileDialog::row_opened() {
    const int row = chosen();
    if (row < 0) return;
    if (rows[(size_t)row].folder) go(path_of(FileRow(rows[(size_t)row])));
    else run_button(ok);
}

/* A pattern in the name field becomes that of the type. */
void ZineFileDialog::type_chosen() {
    typed_pattern.clear();
    if (is_pattern(name->field->value())) name->field->value(patterns[(size_t)type->value()].c_str());
    refresh();
}

int ZineFileDialog::handle(int event) {
    if (event == FL_KEYDOWN) {
        const int key = Fl::event_key();
        const bool in_list = Fl::focus() == files || Fl::focus() == table;
        if (key == FL_BackSpace && in_list) return go_up(), 1;
        if (key == FL_F + 5) return refresh(), 1;
        if (key == FL_F + 4 && !Fl::event_alt() && Fl::focus() != name->field && Fl::focus() != type) {
            look_in->take_focus();
            look_in->drop();
            return 1;
        }
        if ((key == FL_Enter || key == FL_KP_Enter || key == FL_Escape) && Fl::focus() && Fl::focus()->parent() == files)
            return Fl::focus()->handle(event); /* the name being edited */
    }
    return ZineDialog::handle(event);
}

void ZineFileDialog::confirm() {
    const int row = chosen();
    if ((Fl::focus() == files || Fl::focus() == table) && row >= 0 && rows[(size_t)row].folder) return row_opened();
    std::string typed = name->field->value();
    typed.erase(0, typed.find_first_not_of(" \""));
    typed.erase(typed.find_last_not_of(" \"") + 1);
    if (typed.empty()) return;
    if (is_pattern(typed.c_str())) {
        typed_pattern = typed;
        return refresh();
    }
    char path[FLTK_PATH_SIZE];
    int found = g_cb.find_file(folder.c_str(), typed.c_str(), path);
    if (found == FLTK_FILE_FOLDER) {
        name->field->value("");
        go(path);
        return;
    }
    const char* const last = strrchr(path, '\\');
    if (found == FLTK_FILE_MISSING && !extension.empty() && !(last && strchr(last, '.'))) {
        char longer[FLTK_PATH_SIZE];
        const int other = g_cb.find_file(folder.c_str(), (typed + "." + extension).c_str(), longer);
        if (saves || other == FLTK_FILE_FILE) {
            found = other;
            memcpy(path, longer, sizeof(path));
        }
    }
    const std::string full = path[0] ? path : typed;
    name->field->take_focus();
    name->field->select_all();
    if (path[0] == 0 || (found == FLTK_FILE_NO_FOLDER && (saves || flags & (kPathMustExist | kFileMustExist)))) {
        say(full + "\nPath does not exist.\nPlease verify the correct path was given.");
        return;
    }
    if (!saves && found == FLTK_FILE_MISSING) {
        if (flags & kAskCreate) {
            if (!say(full + "\nThis file does not exist.\n\nCreate the file?", true)) return;
        } else if (flags & kFileMustExist) {
            say(full + "\nFile not found.\nPlease verify the correct file name was given.");
            return;
        }
    }
    if (saves && found == FLTK_FILE_FILE && flags & kAskReplace && !say(full + " already exists.\nDo you want to replace it?", true)) return;

    if (!g_file_names) g_file_names = new std::vector<std::string>();
    g_file_names->erase(std::remove(g_file_names->begin(), g_file_names->end(), typed), g_file_names->end());
    g_file_names->insert(g_file_names->begin(), typed);
    if (g_file_names->size() > 10) g_file_names->pop_back();
    g_cb.file(full.c_str(), type->value() + 1, read_only && read_only->value());
    close();
}

void fltk_set_file_icons(const unsigned char* small, const unsigned char* large) {
    g_file_icons[0] = small;
    g_file_icons[1] = large;
}

void fltk_add_file(const fltk_file_entry* entry) {
    if (g_listed) g_listed->push_back({entry->name, entry->path, entry->type, entry->icon, entry->is_folder != 0, entry->size, entry->modified});
}

void fltk_open_file_dialog(const fltk_file_dialog* request) {
    static ZineFileDialog* last = nullptr;
    delete last;
    last = new ZineFileDialog(*request);
    show_host_dialog(last, last->first());
    last->first()->select_all();
}

/* ─────────────────────────────── folder dialog */

/* The folders from Desktop down. Each is read when its branch opens. */
class ZineFolderTree : public ZineList {
public:
    struct Node {
        std::string name, path;
        int icon;
        bool opens, open, listed;
        std::vector<std::unique_ptr<Node>> inside;
    };

    ZineFolderTree(int x, int y, int w, int h) : ZineList(x, y, w, h, kTree, kButtons | kLines) {
        if (g_file_icons[0]) set_pictures(false, 16, 16, g_file_icons[0], kIconCount * 16 * 16 * 4);
    }
    ~ZineFolderTree() override;
    /* Starts at the folder `from`, see fltk_folder_dialog, and selects `path`. */
    void start(const std::string& from, const std::string& path);
    const Node* chosen() const {
        const int item = selected_item();
        return item >= 0 ? rows[(size_t)item] : nullptr;
    }

protected:
    void report(int event, int detail) override;

private:
    std::unique_ptr<Node> root;
    std::vector<Node*> rows;
    void read(Node& node);
    void list_rows(const Node* selected);
};
ZineFolderTree::~ZineFolderTree() = default;

static std::unique_ptr<ZineFolderTree::Node> folder_node(const std::string& name, const std::string& path, int icon, bool opens = true) {
    std::unique_ptr<ZineFolderTree::Node> node(new ZineFolderTree::Node());
    node->name = name;
    node->path = path;
    node->icon = icon;
    node->opens = opens;
    return node;
}

/* The folders inside of one, without its files. */
static std::vector<FileRow> folders_in(const std::string& path) {
    std::vector<FileRow> found;
    g_listed = &found;
    g_cb.list_folder(path.c_str(), "|"); /* no file is called that */
    g_listed = nullptr;
    found.erase(std::remove_if(found.begin(), found.end(), [](const FileRow& row) { return !row.folder; }), found.end());
    return found;
}

void ZineFolderTree::read(Node& node) {
    if (node.listed) return;
    node.listed = true;
    if (node.icon == kDesktopIcon) {
        node.inside.push_back(folder_node("My Documents", "C:\\My Documents", kDocumentsIcon));
        node.inside.push_back(folder_node("My Computer", "", kComputerIcon));
    }
    for (const FileRow& row : folders_in(node.path)) {
        const std::string path = !row.path.empty() ? row.path : node.path + (node.path.back() == '\\' ? "" : "\\") + row.name;
        /* Windows also leaves it to the first opening whether a remote folder has any. */
        node.inside.push_back(folder_node(row.name, path, row.icon, path.empty() || path[0] != 'C' || !folders_in(path).empty()));
    }
    node.opens = !node.inside.empty();
}

/* Builds the rows again: ZineList takes them all at once. */
void ZineFolderTree::list_rows(const Node* selected) {
    const int top = vposition(), across = hposition();
    std::vector<RowShape> shapes;
    std::vector<std::pair<Node*, unsigned short>> next = {{root.get(), 0}};
    remove_all();
    rows.clear();
    while (!next.empty() && rows.size() < 0xFFFF) {
        Node* const node = next.back().first;
        const unsigned short parent = next.back().second;
        next.pop_back();
        rows.push_back(node);
        add(node->name.c_str());
        shapes.push_back({parent, node->open, node->opens, {(short)node->icon, (short)(node->icon == kFolderIcon ? kOpenFolderIcon : node->icon)}, 0});
        for (size_t i = node->inside.size(); i--;) next.push_back({node->inside[i].get(), (unsigned short)rows.size()});
    }
    shape_rows((const unsigned char*)shapes.data(), (int)shapes.size());
    scroll_to(top, across);
    select_item((int)(std::find(rows.begin(), rows.end(), selected) - rows.begin()));
}

void ZineFolderTree::report(int event, int detail) {
    if (event != FLTK_EVT_BRANCH) return;
    Node& node = *rows[(size_t)(detail >> 1)];
    node.open = detail & 1;
    if (!node.open || node.listed) return;
    const Node* const before = chosen();
    read(node);
    list_rows(before);
}

void ZineFolderTree::start(const std::string& from, const std::string& path) {
    const size_t last = from.find_last_of('\\');
    root = from.empty() ? folder_node("Desktop", "C:\\Desktop", kDesktopIcon) : from == "\\" ? folder_node("My Computer", "", kComputerIcon)
                        : folder_node(last == std::string::npos || last + 1 == from.size() ? from : from.substr(last + 1), from, kFolderIcon);
    Node* at = root.get();
    read(*at);
    at->open = at->opens;
    /* Down to the folder, by way of My Computer. */
    if (strcasecmp(path.c_str(), at->path.c_str()) != 0) for (bool deeper = !path.empty(); deeper;) {
        deeper = false;
        for (const auto& node : at->inside) {
            const size_t length = node->path.size();
            const bool on_way = node->icon == kComputerIcon ||
                (strncasecmp(node->path.c_str(), path.c_str(), length) == 0 && (path.size() == length || path[length] == '\\' || node->path.back() == '\\'));
            if (!on_way) continue;
            at->open = true;
            at = node.get();
            if (path.size() > length) read(*at);
            deeper = path.size() > length;
            break;
        }
    }
    list_rows(at);
}

class ZineFolderDialog : public ZineDialog {
public:
    explicit ZineFolderDialog(const fltk_folder_dialog& request);
    ~ZineFolderDialog() override;
    ZineFolderTree* tree;

private:
    const bool on_disk; /* only a folder with a path will do */
    void row_chosen();
};
ZineFolderDialog::~ZineFolderDialog() = default;

ZineFolderDialog::ZineFolderDialog(const fltk_folder_dialog& request)
    : ZineDialog(312, 321, "Browse for Folder"), on_disk(request.on_disk != 0) {
    const int wide = w() - 2 * dialog_margin, top = dialog_margin + 3 * line_h + dialog_gap;
    ZineText* const text = new ZineText(FL_NO_BOX, dialog_margin, dialog_margin, wide, 3 * line_h, nullptr, FL_ALIGN_TOP_LEFT | FL_ALIGN_WRAP);
    text->copy_label(request.text);
    tree = new ZineFolderTree(dialog_margin, top, wide, h() - top - 2 * dialog_margin - button_h);
    tree->tooltip("Folders");
    tree->callback([](Fl_Widget* w, void*) { ((ZineFolderDialog*)w->window())->row_chosen(); });
    add_confirm_cancel(this, "OK", [](Fl_Widget* b, void*) {
        ZineFolderDialog* const dialog = (ZineFolderDialog*)b->window();
        const ZineFolderTree::Node* const node = dialog->tree->chosen();
        if (!node) return;
        g_cb.file(node->path.c_str(), 0, 0);
        dialog->close();
    });
    tree->start(request.root, request.folder);
    row_chosen();
}

void ZineFolderDialog::row_chosen() {
    const ZineFolderTree::Node* const node = tree->chosen();
    if (node && (!node->path.empty() || !on_disk)) ok->activate();
    else ok->deactivate();
}

void fltk_open_folder_dialog(const fltk_folder_dialog* request) {
    static ZineFolderDialog* last = nullptr;
    delete last;
    last = new ZineFolderDialog(*request);
    show_host_dialog(last, last->tree);
}

/* ─────────────────────────────── font dialog */

/* The family of a font: FLTK lists a font for each style, named "Family Style". */
static std::string font_family(Fl_Font font, int* style) {
    std::string name = Fl::get_font_name(font, style);
    for (const char* word : {" Italic", " Oblique", " Bold", " Book", " Regular"}) {
        const size_t len = strlen(word);
        if (name.size() > len && strcasecmp(name.c_str() + name.size() - len, word) == 0) name.resize(name.size() - len);
    }
    return name;
}

/* The font FLTK lists for a family and style, or -1. */
static Fl_Font find_font(const char* face, int bold, int italic) {
    const int count = Fl::set_fonts();
    for (int i = 0; i < count; i++) {
        int style = 0;
        const std::string family = font_family(i, &style);
        if (style == (bold ? FL_BOLD : 0) + (italic ? FL_ITALIC : 0) && strcasecmp(family.c_str(), face) == 0) return i;
    }
    return -1;
}

/* A field of the Font dialog over the list of what it takes. */
struct FontColumn { ZineField* in; ZineList* list; };
static FontColumn g_font_face, g_font_style, g_font_size;
static ZineText* g_font_sample = nullptr;

static const char* const kFontStyles[] = {"Regular", "Italic", "Bold", "Bold Italic"}; /* bit 0 is italic, bit 1 bold */

static NumberField font_size_field(void) { return {g_font_size.in, "Size", 1, 72, 0}; }

/* The index into kFontStyles of the style named in the dialog, or -1. */
static int font_style(void) {
    for (int i = 0; i < 4; i++) if (strcasecmp(g_font_style.in->value(), kFontStyles[i]) == 0) return i;
    return -1;
}

static void show_font_sample(void) {
    const int style = font_style() < 0 ? 0 : font_style(), italic = style & 1, bold = style >> 1;
    const Fl_Font font = find_font(g_font_face.in->value(), bold, italic);
    g_font_sample->labelfont(font >= 0 ? font : slot_of(guest_font_name(g_font_face.in->value(), bold != 0, italic != 0, false)));
    int points = 0;
    if (parse_number(font_size_field(), &points)) g_font_sample->labelsize((points * 96 + 36) / 72); /* in pixels, at 96 dpi */
    g_font_sample->redraw();
}

static const int font_top = 27; /* of the fields */
static void add_font_column(FontColumn& column, int x, int w, const char* caption, const char* name, const char* value) {
    add_caption(x, dialog_margin, w, caption);
    column.in = add_field(x, font_top, w, name, value);
    column.in->callback([](Fl_Widget* field, void* own) {
        clear_field_error(field, nullptr);
        ((const FontColumn*)own)->list->select_text(((ZineField*)field)->value());
        show_font_sample();
    }, &column);
    column.list = new ZineList(x, font_top + edit_h - 2, w, 7 * line_h + 4);
    column.list->has_scrollbar(Fl_Browser_::VERTICAL);
    column.list->tooltip(name);
    column.list->callback([](Fl_Widget* list, void* own) {
        const FontColumn& from = *(const FontColumn*)own;
        const char* line = from.list->text(from.list->value());
        if (!line) return;
        clear_field_error(list, nullptr);
        from.in->value(line);
        show_font_sample();
    }, &column);
}

void fltk_open_font_dialog(const char* face, int size, int bold, int italic) {
    ZineDialog* win = new_host_dialog(435, 231, "Font");
    char points[16];
    snprintf(points, sizeof(points), "%d", size < 1 ? 10 : size > 72 ? 72 : size);
    /* A face this host lacks stays the answer unless the user picks another. */
    add_font_column(g_font_face, dialog_margin, 150, "&Font:", "Font", face);
    add_font_column(g_font_style, 171, 100, "Font st&yle:", "Font style", kFontStyles[(bold ? 2 : 0) + (italic ? 1 : 0)]);
    add_font_column(g_font_size, 281, 56, "&Size:", "Size", points);

    std::vector<std::string> families;
    const int count = Fl::set_fonts();
    for (int i = 0; i < count; i++) {
        int style = 0;
        const std::string family = font_family(i, &style);
        if (!style && !strchr(family.c_str(), ',')) families.push_back(family); /* the commas are of set_look's list */
    }
    std::sort(families.begin(), families.end(), [](const std::string& a, const std::string& b) {
        return strcasecmp(a.c_str(), b.c_str()) < 0;
    });
    families.erase(std::unique(families.begin(), families.end()), families.end());
    for (const std::string& family : families) g_font_face.list->add(family.c_str());
    for (const char* style : kFontStyles) g_font_style.list->add(style);
    for (const char* step : {"8", "9", "10", "11", "12", "14", "16", "18", "20", "22", "24", "26", "28", "36", "48", "72"}) {
        g_font_size.list->add(step);
    }

    add_confirm_cancel(win, 349, font_top, 0, button_h + 4, "OK", [](Fl_Widget* w, void*) {
        if (!g_font_face.in->value()[0]) { field_error(g_font_face.in, "Type a font name."); return; }
        const int style = font_style();
        if (style < 0) { field_error(g_font_style.in, "Choose a style: Regular, Italic, Bold, Bold Italic."); return; }
        int chosen = 0;
        if (!read_number(font_size_field(), &chosen)) return;
        g_cb.font(g_font_face.in->value(), chosen, style >> 1, style & 1);
        dialog_of(w)->close();
    });
    add_group(dialog_margin, 149, 326, 71, "Sample");
    g_font_sample = new ZineText(FL_THIN_DOWN_BOX, dialog_margin + group_side, 149 + group_top, 310, 46, "AaBbYyZz", FL_ALIGN_CENTER);
    add_error_slot(win, 349, win->cancel->y() + button_h + dialog_gap, button_w, 5, FL_ALIGN_TOP_LEFT);

    for (const FontColumn& column : {g_font_face, g_font_style, g_font_size}) column.list->select_text(column.in->value());
    show_font_sample();
    show_host_dialog(win, g_font_face.in);
}

/* ─────────────────────────────── edit / rich-edit control */

template <class W> static W* place_editor(W* editor) {
    /* Matches the web textarea's aria-label; without it the native editor
       is announced as a bare edit box (WCAG 4.1.2). */
    editor->tooltip("Text editor");
    g_window->add(editor);
    editor->take_focus();
    g_window->redraw();
    return editor;
}

void fltk_edit_show(unsigned style, int rich) {
    if (!g_window) return;
    delete edit_widget();
    g_edit_line = nullptr;
    g_edit_lines = nullptr;
    Fl_Group::current(nullptr);
    /* Over the whole canvas until the guest sizes it, as on the web. */
    const int top = bar_h(), w = g_window->w(), h = g_window->h() - top, most = 65536; /* the renderer's edit buffer */
    if (style & 4) { /* ES_MULTILINE */
        g_edit_lines = place_editor(new ZineEditor(0, top, w, h, most, style, rich != 0));
        /* As #edit-control of win2k.css, in --font-mono, until WM_SETFONT. */
        g_edit_lines->textfont(FL_COURIER);
        g_edit_lines->textsize(mono_size);
        g_edit_lines->callback([](Fl_Widget*, void*) { g_cb.edit_text(g_edit_lines->text().c_str()); });
    } else {
        g_edit_line = place_editor(new ZineField(0, top, w, h));
        g_edit_line->keeps_selection = style & 0x100;
        g_edit_line->maximum_size(most);
        g_edit_line->callback([](Fl_Widget*, void*) { g_cb.edit_text(g_edit_line->value()); });
        g_edit_line->when(FL_WHEN_CHANGED);
    }
}

void fltk_edit_resize(int x, int y, int w, int h) {
    if (Fl_Widget* editor = edit_widget()) {
        editor->resize(x, y + bar_h(), w, h);
        g_window->redraw();
    }
}

void fltk_edit_set_text(const char* text) {
    if (g_edit_lines) g_edit_lines->set_text(text);
    if (g_edit_line) g_edit_line->set_text(text);
    report_edit_selection(false);
}

/* The guest is told of a selection only when the user made it. */
static void report_edit_selection(bool to_guest) {
    static int known_start = 0, known_end = 0;
    int start = 0, end = 0;
    if (g_edit_lines) g_edit_lines->get_selection(start, end);
    else if (g_edit_line) {
        start = std::min(g_edit_line->insert_position(), g_edit_line->mark());
        end = std::max(g_edit_line->insert_position(), g_edit_line->mark());
    }
    if (start == known_start && end == known_end) return;
    known_start = start;
    known_end = end;
    if (to_guest) emit(FLTK_EVT_EDIT_SELECT, start, end);
}

void fltk_edit_focus(void) {
    if (edit_widget() && !g_dialog) edit_widget()->take_focus();
}

void fltk_edit_set_sel(int start, int end) {
    if (!edit_widget()) return;
    const int len = g_edit_lines ? g_edit_lines->buffer()->length() : g_edit_line->size();
    if (start < 0) start = 0;
    if (end < 0 || end > len) end = len;
    if (start > len) start = len;
    if (g_edit_lines) g_edit_lines->select(start, end);
    else g_edit_line->insert_position(end, start);
    report_edit_selection(false);
}

void fltk_edit_replace_sel(const char* text) {
    if (g_edit_lines) g_edit_lines->replace_selection(text);
    if (g_edit_line) {
        g_edit_line->when(FL_WHEN_NEVER); /* the callback reports the user's changes */
        g_edit_line->replace(g_edit_line->insert_position(), g_edit_line->mark(), without_cr(text).c_str());
        g_edit_line->when(FL_WHEN_CHANGED);
    }
    report_edit_selection(false);
}

/* ─────────────────────────────── print dialog */

static NumberField g_print_from, g_print_to, g_print_copies;

void fltk_open_print_dialog(int from_page, int to_page, int min_page, int max_page, int copies) {
    /* A guest that leaves the limits 0 has none: the fields are 16-bit. */
    const int lo = min_page > 0 ? min_page : 1, hi = max_page >= lo ? max_page : 65535;
    const int w = 300, in = dialog_margin + group_side;
    ZineDialog* win = new_host_dialog(w + 2 * dialog_margin, 176, "Print");

    add_group(dialog_margin, dialog_margin, w, 66, "Print range");
    const int range = dialog_margin + group_top, count = 85 + group_top;
    add_field_caption(in, range, 32, "&From:");
    g_print_from = add_number(in + 38, range, 48, "From page", from_page, lo, hi);
    add_field_caption(in + 104, range, 20, "&To:");
    g_print_to = add_number(in + 128, range, 48, "To page", to_page < from_page ? from_page : to_page, lo, hi);
    char limits[80];
    snprintf(limits, sizeof(limits), "Enter page numbers from %d to %d.", lo, hi);
    add_caption(in, range + edit_h + dialog_gap, w - 2 * group_side, limits);

    add_group(dialog_margin, 85, w, 46, "Copies");
    add_field_caption(in, count, 110, "Number of &copies:");
    g_print_copies = add_number(in + 128, count, 48, "Copies", copies, 1, 999);

    add_confirm_cancel(win, "&Print", [](Fl_Widget* button, void*) {
        int from, to, sets;
        if (!read_number(g_print_from, &from) || !read_number(g_print_to, &to)) return;
        if (to < from) { field_error(g_print_to.in, "The \"To\" page cannot be before the \"From\" page."); return; }
        if (!read_number(g_print_copies, &sets)) return;
        g_cb.print(from, to, sets);
        dialog_of(button)->close();
    });
    add_error_slot(win, dialog_margin);
    show_host_dialog(win, g_print_from.in);
}

/* ─────────────────────────────── find / replace dialog (modeless) */

static ZineField* g_find_input = nullptr;
static ZineField* g_repl_input = nullptr;
static ZineCheck* g_find_match = nullptr;
static ZineCheck* g_find_up = nullptr; /* null in Replace, which searches down */

static void find_cb(Fl_Widget*, void* data) {
    const char* action = (const char*)data;
    /* Empty search: keep the dialog open and say so inline, as the web twin
       does; a posted no-op would look like a failed search. Close always
       passes. */
    if (strcmp(action, "close") != 0 && !g_find_input->value()[0]) {
        field_error(g_find_input, "Type the text to find.");
        return;
    }
    clear_field_error(g_find_input, nullptr);
    g_cb.find(action, g_find_input->value(), g_repl_input ? g_repl_input->value() : "",
              g_find_match->value(), g_find_up && g_find_up->value() ? 0 : 1);
}

static ZineDialog* g_find_window = nullptr;

void fltk_close_find_dialog(void) {
    if (g_find_window) g_find_window->close();
    delete g_find_window;
    g_find_window = nullptr;
}

void fltk_open_find_dialog(const char* find_text, const char* replace_text, int is_replace) {
    const int w = 402, field = 86, right = w - dialog_margin - button_w, field_w = right - 10 - field;
    new_host_dialog(g_find_window, w, is_replace ? 126 : 102, is_replace ? "Replace" : "Find");

    const int pitch = button_h + 4; /* of the buttons; the fields of Replace keep to it */
    add_field_caption(dialog_margin, dialog_margin, field - dialog_margin, "Fi&nd what:");
    g_find_input = add_field(field, dialog_margin, field_w, "Find what", find_text);
    g_repl_input = nullptr;
    g_find_up = nullptr;
    if (is_replace) {
        add_field_caption(dialog_margin, dialog_margin + pitch, field - dialog_margin, "Re&place with:");
        g_repl_input = add_field(field, dialog_margin + pitch, field_w, "Replace with", replace_text);
    }
    add_error_slot(g_find_window, field, (g_repl_input ? g_repl_input : g_find_input)->y() + edit_h + 3, field_w);
    const int options = is_replace ? dialog_margin + 3 * pitch + 3 : 50 + group_top;
    g_find_match = add_check(dialog_margin, options, 110, "Match &case", false);
    if (!is_replace) {
        const int group = right - 10 - 126;
        add_group(group, options - group_top, 126, 41, "Direction");
        g_find_up = add_check(group + group_side, options, 44, "&Up", false, true);
        add_check(group + group_side + 50, options, 56, "&Down", true, true);
    }

    int y = dialog_margin;
    const auto add = [&](const char* label, const char* action) {
        ZineButton* b = add_button(right, y, button_w, label, find_cb, (void*)action);
        y += pitch;
        return b;
    };
    g_find_window->ok = add("&Find Next", "find_next");
    g_find_window->ok->is_default = true;
    if (is_replace) {
        add("&Replace", "replace");
        add("Replace &All", "replace_all");
    }
    g_find_window->cancel = add("Cancel", "close");
    show_host_dialog(g_find_window, g_find_input, false);
}

/* ─────────────────────────────── page setup dialog */

static NumberField g_ps_margins[4]; /* left, top, right, bottom */
static ZineCheck* g_ps_landscape = nullptr;
static int g_ps_paper_w = 0;
static int g_ps_paper_h = 0;

/* A small page with lines of text inside the margins of the dialog. */
class ZinePage : public Fl_Widget {
public:
    ZinePage(int x, int y, int w, int h) : Fl_Widget(x, y, w, h) {}
    ~ZinePage() override;

protected:
    void draw() override;
};
ZinePage::~ZinePage() = default;
void ZinePage::draw() {
    fl_rectf(x(), y(), w(), h(), sys_face);
    const bool wide = g_ps_landscape->value() != 0;
    const int paper_w = wide ? g_ps_paper_h : g_ps_paper_w, paper_h = wide ? g_ps_paper_w : g_ps_paper_h;
    const float scale = 96.0f / (paper_w > paper_h ? paper_w : paper_h);
    const int page_w = (int)(paper_w * scale) + 2, page_h = (int)(paper_h * scale) + 2;
    const int left = x() + (w() - page_w) / 2, top = y() + (h() - page_h) / 2;
    fl_rectf(left + 3, top + 3, page_w, page_h, sys_shadow);
    draw_edge_box<edge_line>(left, top, page_w, page_h, sys_window);
    int inset[4];
    for (int i = 0; i < 4; i++) {
        int margin = 0;
        parse_number(g_ps_margins[i], &margin);
        const float px = margin * scale;
        inset[i] = 1 + (px < 48 ? (int)px : 48);
    }
    const int text_w = page_w - inset[0] - inset[2], text_h = page_h - inset[1] - inset[3];
    if (text_w < 3 || text_h < 3) return;
    draw_focus_dots(left + inset[0], top + inset[1], text_w, text_h, sys_shadow);
    /* Paragraphs of six lines, the first one indented and the last one short */
    for (int line = 0; 3 * line + 3 < text_h - 2; line++) {
        const int indent = line % 6 ? 0 : 5, room = text_w - 6 - indent;
        const int width = line % 6 == 5 ? room / 2 : room;
        if (width > 0) fl_rectf(left + inset[0] + 3 + indent, top + inset[1] + 3 * line + 3, width, 1, sys_shadow);
    }
}

void fltk_open_page_setup_dialog(int left, int top, int right, int bottom, int paper_w, int paper_h, int orientation, const char* units) {
    /* The dialog does not change the paper; US Letter when the guest names none. */
    g_ps_paper_w = paper_w > 0 ? paper_w : 8500;
    g_ps_paper_h = paper_h > 0 ? paper_h : 11000;
    const int w = 340, in = dialog_margin + group_side;
    ZineDialog* win = new_host_dialog(w + 2 * dialog_margin, 296, "Page Setup");
    static ZinePage* page;
    page = new ZinePage(dialog_margin, dialog_margin, w, 110);

    const int half = in + w / 2;
    add_group(dialog_margin, 129, w, 41, "Orientation");
    ZineCheck* portrait = add_check(in, 129 + group_top, 100, "P&ortrait", orientation == 0, true);
    g_ps_landscape = add_check(half, 129 + group_top, 100, "L&andscape", orientation != 0, true);
    for (ZineCheck* way : {portrait, g_ps_landscape}) way->callback([](Fl_Widget*, void*) { page->redraw(); });

    const bool metric = strstr(units, "mm") != nullptr; /* of 0.01 mm, else of 0.001 inch */
    add_group(dialog_margin, 178, w, 73, metric ? "Margins (millimeters)" : "Margins (inches)");
    static const char* const names[4][2] = {{"&Left:", "Left margin"}, {"&Top:", "Top margin"}, {"&Right:", "Right margin"}, {"&Bottom:", "Bottom margin"}};
    const int values[4] = {left, top, right, bottom};
    for (const int i : {0, 2, 1, 3}) { /* left and right above top and bottom */
        const int x = i / 2 ? half : in, y = 178 + group_top + i % 2 * (edit_h + dialog_gap);
        add_field_caption(x, y, 46, names[i][0]);
        g_ps_margins[i] = add_number(x + 46, y, 64, names[i][1], values[i], 0, 99999, metric ? 2 : 3);
        g_ps_margins[i].in->callback([](Fl_Widget* field, void*) {
            clear_field_error(field, nullptr);
            page->redraw();
        });
    }

    add_confirm_cancel(win, "OK", [](Fl_Widget* button, void*) {
        int m[4];
        for (int i = 0; i < 4; i++) if (!read_number(g_ps_margins[i], &m[i])) return;
        g_cb.page_setup(m[0], m[1], m[2], m[3], g_ps_paper_w, g_ps_paper_h, g_ps_landscape->value());
        dialog_of(button)->close();
    });
    add_error_slot(win, dialog_margin);
    show_host_dialog(win, g_ps_margins[0].in);
}
