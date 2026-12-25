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
#include <FL/Fl_Tooltip.H>
#include <FL/fl_draw.H>
#include <algorithm>
#include <cstring>
#include <string>
#include <vector>
#include <cstdlib>
#include <cstdio>
#include <cstdint>
#include <strings.h>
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
    sys_error       = 0x9E000000, /* not a system color: text about a refused field */

    /* Not drawn here: the window manager has the desktop and the captions, and no
       tooltip shows. */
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

/* The inks of the pictures, by letter: ICON_COLORS of app.js. */
struct Ink { char letter; Fl_Color color; };
static const Ink inks[] = {
    {'K', 0x00000000}, {'G', sys_shadow}, {'F', sys_light}, {'W', sys_hilight}, {'D', sys_dk_shadow},
    {'N', 0x0A246A00}, {'A', 0x1E428400}, {'B', 0x3A6EA500}, {'7', 0x6A9CCF00}, {'S', 0xA6CAF000},
    {'g', 0x8BAC0F00}, {'+', 0xC0DC4000}, {'8', 0x64800A00}, {'9', 0xECF8A000}, {'H', 0x445C0400},
    {'*', 0x26360000}, {'j', 0xA0701800}, {'l', 0xFFF8A000}, {'f', 0xFFD82000}, {'n', 0xD8A00000},
    {'1', 0x780C0400}, {'2', 0xFFC0A800}, {'3', 0xF8684800}, {'4', 0xE8382000}, {'5', 0xD0201000},
    {'6', 0xA8180800},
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

/* --font-ui. FLTK takes the first family of the list that the host has; macOS has
   Tahoma. */
#ifdef __APPLE__
static const char font_ui[] = "Tahoma";
#else
static const char font_ui[] = "Tahoma,DejaVu Sans Condensed,Verdana,DejaVu Sans,sans";
#endif

/* Pixels. */
static const int font_size = 11; /* 8pt at 96 DPI */
static const int mono_size = 13; /* in the guest's text editor */
static const int icon_size = 32;
static const int scrollbar_w = 16;
static const int menubar_h = 20; /* FLTK leaves a pixel above and below an open title of 18 */
static const int menu_row_h = 17;
static const int menu_gutter = 17; /* left of the text for the check mark, right of it for the arrow */
static const int statusbar_h = 20;
static const int check_w = 13, radio_w = 12, check_text_x = 18;
static const int combo_h = 22;
static const int list_row_h = 13, view_row_h = 14, tree_row_h = 16; /* list box, list view, tree view */
static const int tree_branch_w = 20; /* left of the names */
static const int tab_strip_h = 22;
static const int block_w = 8, block_pitch = 10; /* of a progress bar */
static const int thumb_w = 11, thumb_h = 21; /* of a trackbar */
static const int swatch_w = 18, swatch_h = 15, swatch_pitch_x = 26, swatch_pitch_y = 22;
/* The host dialogs, as in dialogs.css. */
static const int dialog_margin = 11, dialog_gap = 6;
static const int button_w = 75, button_h = 23, edit_h = 21, line_h = 13;
static const int group_top = 17, group_side = 8; /* from the edge of a group box to what is in it */
static const int message_w = 440, message_h = 240; /* of the text of a message box, at most */

/* ───────────────────────────────────────────────── globals */

static Fl_Double_Window* g_window  = nullptr;
static Fl_Menu_Bar*      g_menubar = nullptr;
static Fl_Box*           g_canvas  = nullptr;
static Fl_RGB_Image*     g_image   = nullptr;
static unsigned char*    g_imgbuf  = nullptr;   /* owned copy of BGRA pixels */
static int               g_img_w   = 0;
static int               g_img_h   = 0;
static Fl_RGB_Image*     g_app_icon = nullptr;  /* the guest's own, at most 32x32 */

static fltk_callbacks    g_cb;

/* Guest-control registry (filled by register_ctrl far below): the
   window's key guard reads it, so the storage is declared here. */
struct CtrlEntry { int id; Fl_Widget* widget; char cls[64]; };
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
static const Fl_Boxtype kMenuBox    = (Fl_Boxtype)(FL_FREE_BOXTYPE + 1);
static const Fl_Boxtype kListBox    = (Fl_Boxtype)(FL_FREE_BOXTYPE + 2);
static const Fl_Boxtype kTrackBox   = (Fl_Boxtype)(FL_FREE_BOXTYPE + 3);
/* An odd number: fl_down() of it, which FLTK draws, is the same box. */
static const Fl_Boxtype kThumbBox   = (Fl_Boxtype)((FL_FREE_BOXTYPE + 4) | 1);

/* The track of a scroll bar: face and white, pixel by pixel. */
static void draw_track(int x, int y, int w, int h, Fl_Color) {
    static const int kTile = 32;
    static Fl_RGB_Image* tile = nullptr;
    if (!tile) {
        unsigned char* rgb = new unsigned char[kTile * kTile * 3];
        for (int i = 0; i < kTile * kTile; i++) {
            const Fl_Color c = (i + i / kTile) % 2 ? sys_face : sys_hilight;
            for (int channel = 0; channel < 3; channel++) rgb[i * 3 + channel] = (unsigned char)(c >> (24 - 8 * channel));
        }
        tile = new Fl_RGB_Image(rgb, kTile, kTile, 3);
    }
    fl_push_clip(x, y, w, h);
    for (int top = y - y % kTile; top < y + h; top += kTile) {
        for (int left = x - x % kTile; left < x + w; left += kTile) tile->draw(left, top);
    }
    fl_pop_clip();
}

/* Text in the era face, clipped to its box. */
static void draw_text(const char* text, int x, int y, int w, int h, Fl_Align align, Fl_Color color, bool enabled = true) {
    fl_font(FL_HELVETICA, font_size);
    align |= FL_ALIGN_CLIP;
    if (!enabled) {
        fl_color(sys_hilight);
        fl_draw(text, x + 1, y + 1, w, h, align, nullptr, 0);
    }
    fl_color(enabled ? color : sys_gray_text);
    fl_draw(text, x, y, w, h, align, nullptr, 0);
}

/* FLTK tells a label the state of its widget or row by the color alone: the text
   color averaged with gray when disabled, white when selected. */
static bool label_enabled(const Fl_Label* o) { return o->color != fl_inactive(sys_text); }
static bool label_selected(const Fl_Label* o) { return o->color == FL_WHITE; }

/* FLTK's normal label reads '@' as the start of a drawing symbol and drops the
   text after it; a guest's "user@host" is text. */
static const Fl_Labeltype kPlainLabel = FL_FREE_LABELTYPE;
static void draw_plain_label(const Fl_Label* o, int x, int y, int w, int h, Fl_Align align) {
    fl_font(o->font, o->size);
    const bool enabled = label_enabled(o);
    if (!enabled) {
        fl_color(sys_hilight);
        fl_draw(o->value, x + 1, y + 1, w, h, align, o->image, 0);
    }
    fl_color(enabled ? o->color : sys_gray_text);
    fl_draw(o->value, x, y, w, h, align, o->image, 0);
}
static void measure_plain_label(const Fl_Label* o, int& w, int& h) {
    fl_font(o->font, o->size);
    fl_measure(o->value, w, h, 0);
}

/* The rows of menus and drop-down lists. FLTK gives a row the height its label
 * measures plus Fl::menu_linespacing(), fills it with one color and hands the
 * label a box inside it, so the labels below paint the whole row themselves. */
static const int kRowSlack = 6; /* menu_linespacing */

static const Fl_Labeltype kMenuLabel    = (Fl_Labeltype)(FL_FREE_LABELTYPE + 1);
static const Fl_Labeltype kCheckedLabel = (Fl_Labeltype)(FL_FREE_LABELTYPE + 2);
static const Fl_Labeltype kRuleLabel    = (Fl_Labeltype)(FL_FREE_LABELTYPE + 3); /* a separator */
static const Fl_Labeltype kTitleLabel   = (Fl_Labeltype)(FL_FREE_LABELTYPE + 4); /* in the menu bar */
static const Fl_Labeltype kListLabel    = (Fl_Labeltype)(FL_FREE_LABELTYPE + 5); /* in a drop-down list */

/* The row around the label box (x, y, w, h). FLTK's window is one pixel short of
   the last row. */
static void draw_row(int& x, int& y, int& w, int& h, Fl_Boxtype menu_box, Fl_Color fill) {
    x -= 3;
    y -= 2;
    w += 7;
    h += kRowSlack;
    const int bottom = Fl_Window::current()->h() - Fl::box_dy(menu_box);
    fl_rectf(x, y, w, y + h > bottom ? bottom - y : h, fill);
}

/* The 7x7 check mark. */
static void draw_check_mark(int x, int y, Fl_Color c) {
    static const int top[7] = {2, 3, 4, 3, 2, 1, 0};
    for (int i = 0; i < 7; i++) fl_rectf(x + i, y + top[i], 1, 3, c);
}

/* "Name\tCtrl+N": `size` is not a text size here but the width that align_accels
   gave the column of the accelerators. */
template <bool checked> static void draw_menu_label(const Fl_Label* o, int x, int y, int w, int h, Fl_Align) {
    const bool enabled = label_enabled(o);
    const Fl_Color color = label_selected(o) ? sys_sel_text : sys_menu_text;
    draw_row(x, y, w, h, kMenuBox, label_selected(o) ? sys_sel : sys_menu);
    const char* tab = strchr(o->value, '\t');
    const std::string name(o->value, tab ? (size_t)(tab - o->value) : strlen(o->value));
    if (checked) {
        if (!enabled) draw_check_mark(x + 6, y + 6, sys_hilight);
        draw_check_mark(x + 5, y + 5, enabled ? color : sys_gray_text);
    }
    if (tab) draw_text(tab + 1, x + w - menu_gutter - o->size, y, o->size + 1, h, FL_ALIGN_LEFT, color, enabled);
    /* The color of the last text is the one FLTK draws a submenu's arrow in. */
    draw_text(name.c_str(), x + menu_gutter, y, w - menu_gutter, h, FL_ALIGN_LEFT, color, enabled);
}
static void measure_menu_label(const Fl_Label* o, int& w, int& h) {
    const char* tab = strchr(o->value, '\t');
    const std::string name(o->value, tab ? (size_t)(tab - o->value) : strlen(o->value));
    fl_font(FL_HELVETICA, font_size);
    w = h = 0;
    fl_measure(name.c_str(), w, h, 0);
    w += 2 * menu_gutter - 7 + (tab ? o->size + 12 : 0);
    h = menu_row_h - kRowSlack;
}
static void draw_rule_label(const Fl_Label*, int x, int y, int w, int h, Fl_Align) {
    draw_row(x, y, w, h, kMenuBox, sys_menu);
    fl_rectf(x + 1, y + h / 2 - 1, w - 2, 1, sys_shadow);
    fl_rectf(x + 1, y + h / 2, w - 2, 1, sys_hilight);
}
static void measure_rule_label(const Fl_Label*, int& w, int& h) {
    w = 0;
    h = menu_row_h - kRowSlack;
}

/* A title in the bar or, once its menu is open, sunken in a window over it. */
static void draw_title_label(const Fl_Label* o, int x, int y, int w, int h, Fl_Align) {
    if (label_selected(o)) {
        w = Fl_Window::current()->w();
        draw_edge_box<edge_sunken>(0, 0, w, h, sys_menu);
        draw_text(o->value, 1, 1, w, h, FL_ALIGN_CENTER, sys_menu_text);
    } else {
        draw_text(o->value, x - 3, y, w + 6, h, FL_ALIGN_CENTER, sys_menu_text, label_enabled(o));
    }
}
static void measure_title_label(const Fl_Label* o, int& w, int& h) {
    measure_plain_label(o, w, h);
    w -= 2; /* FLTK adds 16 between two titles, and 12 for the window of one */
}

static void draw_list_label(const Fl_Label* o, int x, int y, int w, int h, Fl_Align) {
    const bool selected = label_selected(o);
    draw_row(x, y, w, h, kListBox, selected ? sys_sel : sys_window);
    draw_text(o->value, x + 3, y, w - 3, h, FL_ALIGN_LEFT, selected ? sys_sel_text : sys_window_text);
}
static void measure_list_label(const Fl_Label* o, int& w, int& h) {
    measure_plain_label(o, w, h);
    h = list_row_h - kRowSlack;
}

static void set_look(void) {
    Fl::scheme("none");
    Fl::set_color(FL_BACKGROUND_COLOR, sys_face);
    Fl::set_color(FL_BACKGROUND2_COLOR, sys_window);
    Fl::set_color(FL_FOREGROUND_COLOR, sys_text);
    Fl::set_color(FL_SELECTION_COLOR, sys_sel);
    Fl::set_color(FL_INACTIVE_COLOR, sys_gray_text);
    Fl::set_font(FL_HELVETICA, font_ui);
    Fl::set_labeltype(kPlainLabel, draw_plain_label, measure_plain_label);
    Fl::set_labeltype(kMenuLabel, draw_menu_label<false>, measure_menu_label);
    Fl::set_labeltype(kCheckedLabel, draw_menu_label<true>, measure_menu_label);
    Fl::set_labeltype(kRuleLabel, draw_rule_label, measure_rule_label);
    Fl::set_labeltype(kTitleLabel, draw_title_label, measure_title_label);
    Fl::set_labeltype(kListLabel, draw_list_label, measure_list_label);
    Fl::menu_linespacing(kRowSlack);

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
    Fl::set_boxtype(kRefusedBox, draw_edge_box<edge_refused>, 3, 2, 6, 4);
    Fl::set_boxtype(kMenuBox, draw_edge_box<edge_window>, 3, 3, 6, 6);
    Fl::set_boxtype(kListBox, draw_edge_box<edge_line>, 1, 1, 2, 2);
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

/* ───────────────────────────────────────── pictures */

/* Square pictures, one of the inks a pixel. The mark is favicon.svg and the 32px `zine` of ICON_ROWS, which has the rest
 * too. */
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
static const char kInfoPicture[] =
    "................................"
    "............GGGGGGGG............"
    ".........GGGWWWWWWFFKGG........."
    ".......GGWWWWWWWWWWWWFFKG......."
    "......GWWWWWWWWWWWWWWWWFFK......"
    ".....GWWWWWWWWWWWWWWWWWWFFK....."
    "....GWWWWWWWWWBBBNWWWWWWWFFK...."
    "...GWWWWWWWWWWBNNNWWWWWWWWFFK..."
    "..GWWWWWWWWWWWBNNNWWWWWWWWWFFK.."
    "..GWWWWWWWWWWWNNNNWWWWWWWWWFFK.."
    ".GWWWWWWWWWWWWWWWWWWWWWWWWWWFFK."
    ".GWWWWWWWWWWWWWWWWWWWWWWWWWWFFK."
    ".GWWWWWWWWWWWNNNNNWWWWWWWWWWFFK."
    ".GWWWWWWWWWWWNNNNNWWWWWWWWWWFFK."
    ".GWWWWWWWWWWWWBNNNWWWWWWWWWWFFK."
    ".GWWWWWWWWWWWWBNNNWWWWWWWWWWFFK."
    ".GFWWWWWWWWWWWBNNNWWWWWWWWWWFFK."
    "..KWWWWWWWWWWWBNNNWWWWWWWWWFFK.."
    "..GFWWWWWWWWWWBNNNWWWWWWWWWFFK.."
    "...KFWWWWWWWWWBNNNWWWWWWWWFFK..."
    "....KFWWWWWWNNNNNNNNWWWWWFFK...."
    ".....KFWWWWWNNNNNNNNWWWWFFK....."
    "......KFFWWWWWWWWWWWWWWFFK......"
    ".......KKFFFWWWWWWWWWWWFFK......"
    ".........KKKFFFFFFFFWWWFFK......"
    "............KKKKKKKKFWWFFK......"
    "....................KFWFFK......"
    ".....................KFFFK......"
    "......................KFFK......"
    ".......................KFK......"
    "........................K......."
    "................................";
static const char kQuestionPicture[] =
    "................................"
    "............GGGGGGGG............"
    ".........GGGWWWWWWFFKGG........."
    ".......GGWWWWWWWWWWWWFFKG......."
    "......GWWWWWWWWWWWWWWWWFFK......"
    ".....GWWWWWWWWWWWWWWWWWWFFK....."
    "....GWWWWWWWBNNNNNWWWWWWWFFK...."
    "...GWWWWWWWBNNWWNNNWWWWWWWFFK..."
    "..GWWWWWWWWBNNWWNNNWWWWWWWWFFK.."
    "..GWWWWWWWWWWWWWNNNWWWWWWWWFFK.."
    ".GWWWWWWWWWWWWWBNNNWWWWWWWWWFFK."
    ".GWWWWWWWWWWWWBNNNWWWWWWWWWWFFK."
    ".GWWWWWWWWWWWBNNNWWWWWWWWWWWFFK."
    ".GWWWWWWWWWWWBNNWWWWWWWWWWWWFFK."
    ".GWWWWWWWWWWWBNNWWWWWWWWWWWWFFK."
    ".GWWWWWWWWWWWWWWWWWWWWWWWWWWFFK."
    ".GFWWWWWWWWWWWWWWWWWWWWWWWWWFFK."
    "..KWWWWWWWWWWBBNWWWWWWWWWWWFFK.."
    "..GFWWWWWWWWWBNNWWWWWWWWWWWFFK.."
    "...KFWWWWWWWWBNNWWWWWWWWWWFFK..."
    "....KFWWWWWWWWWWWWWWWWWWWFFK...."
    ".....KFWWWWWWWWWWWWWWWWWFFK....."
    "......KFFWWWWWWWWWWWWWWFFK......"
    ".......KKFFFWWWWWWWWWWWFFK......"
    ".........KKKFFFFFFFFWWWFFK......"
    "............KKKKKKKKFWWFFK......"
    "....................KFWFFK......"
    ".....................KFFFK......"
    "......................KFFK......"
    ".......................KFK......"
    "........................K......."
    "................................";
static const char kWarningPicture[] =
    "................................"
    "................................"
    "...............jj..............."
    "..............jlnK.............."
    ".............jlffnK............."
    ".............jlffnK............."
    "............jlffffnK............"
    "............jlffffnK............"
    "...........jlffffffnK..........."
    "...........jlffffffnK..........."
    "..........jlffKKKKffnK.........."
    "..........jlffKKKKffnK.........."
    ".........jlfffKKKKfffnK........."
    ".........jlfffKKKKfffnK........."
    "........jlffffKKKKffffnK........"
    "........jlffffKKKKffffnK........"
    ".......jlfffffKKKKfffffnK......."
    ".......jlfffffKKKKfffffnK......."
    "......jlfffffffKKfffffffnK......"
    "......jlfffffffKKfffffffnK......"
    ".....jlffffffffKKffffffffnK....."
    ".....jlffffffffffffffffffnK....."
    "....jlffffffffffffffffffffnK...."
    "....jlffffffffKKKKffffffffnK...."
    "...jlfffffffffKKKKfffffffffnK..."
    "...jlfffffffffKKKKfffffffffnK..."
    "..jlffffffffffffffffffffffffnK.."
    "..jlffffffffffffffffffffffffnK.."
    ".jlnnnnnnnnnnnnnnnnnnnnnnnnnnnK."
    "..KKKKKKKKKKKKKKKKKKKKKKKKKKKK.."
    "................................"
    "................................";
static const char kErrorPicture[] =
    "................................"
    "..........111111111111.........."
    ".........1222222222222K........."
    "........123334343434442K........"
    ".......12343434344444442K......."
    "......1233343434344444442K......"
    ".....123434343444444445452K....."
    "....12333434343444444444452K...."
    "...1234343434444444454545452K..."
    "..123334343434444444444545452K.."
    ".12343434WWWW4444454WWWW555552K."
    ".123343434WWWW44444WWWW1154551K."
    ".1234343444WWWW454WWWW11555551K."
    ".12434343444WWWW4WWWW115455551K."
    ".123434444444WWWWWWW1155555561K."
    ".1243434444444WWWWW11545555551K."
    ".1234444444454WWWWW15555556561K."
    ".124344444444WWWWWWW4555555551K."
    ".12444444454WWWW1WWWW555656561K."
    ".1244444444WWWW115WWWW55555651K."
    ".124444454WWWW11555WWWW5656561K."
    ".12444444WWWW1154555WWWW565651K."
    "..K24454541111555555611115661K.."
    "...K244445454545555555565651K..."
    "....K2545455555555656565661K...."
    ".....K25454545555555565651K....."
    "......K255555555656565661K......"
    ".......K2545555555565651K......."
    "........K25555656565661K........"
    ".........K211111111111K........."
    "..........KKKKKKKKKKKK.........."
    "................................";

/* 0xRRGGBBAA of a letter; a dot is clear. */
static unsigned ink(char letter) {
    for (const Ink& i : inks) if (i.letter == letter) return i.color | 0xFF;
    return 0;
}

/* The picture lives as long as the program. */
static Fl_RGB_Image* new_picture(const char* rows, int size) {
    unsigned char* rgba = new unsigned char[(size_t)(size * size) * 4];
    for (int i = 0; i < size * size; i++) {
        for (int channel = 0; channel < 4; channel++) rgba[i * 4 + channel] = (unsigned char)(ink(rows[i]) >> (24 - 8 * channel));
    }
    return new Fl_RGB_Image(rgba, size, size, 4);
}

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

/* Reports a pointer event in canvas coordinates, clamped below the menu bar. */
static void emit_mouse(int type) {
    int y = Fl::event_y() - bar_h();
    emit(type, Fl::event_x(), y < 0 ? 0 : y);
}

/* Reports a press or a release of a button Win32 has a message for; `left` is
   the event of the left button. */
static void emit_button(int left) {
    const int button = Fl::event_button();
    if (button >= FL_LEFT_MOUSE && button <= FL_RIGHT_MOUSE) emit_mouse(left + 2 * (button - FL_LEFT_MOUSE));
}

/* Where the pointer went down, for the arrow of a scroll bar held there. */
static int g_press_x = 0, g_press_y = 0;
static void note_press(void) {
    g_press_x = Fl::event_x();
    g_press_y = Fl::event_y();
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

    /* Defined out of line so the vtable is emitted once, in this translation
     * unit. */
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
                note_press();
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
        if (g_menubar) g_menubar->size(w - g_menubar->x(), menubar_h);
        if (g_canvas)  g_canvas->resize(0, bar_h(), w, h - bar_h());
        layout_statusbar();
        emit(FLTK_EVT_RESIZE, w, h - bar_h());
    }
};

ZineWindow::~ZineWindow() = default;

/* A menu bar whose titles rise under the pointer. */
class ZineMenuBar : public Fl_Menu_Bar {
public:
    ZineMenuBar(int x, int y, int w, int h) : Fl_Menu_Bar(x, y, w, h) {}
    ~ZineMenuBar() override;
    int handle(int event) override;

protected:
    void draw() override;

private:
    /* The left edge of the title after `item`, which starts at `left`. */
    int next_title(const Fl_Menu_Item* item, int left) const { return left + item->measure(nullptr, this) + 16; }
    void rise(int title) { if (title != raised) { raised = title; redraw(); } }
    int raised = -1; /* the title under the pointer, counted from 0 */
};
ZineMenuBar::~ZineMenuBar() = default;

/* The titles stand where FLTK opens their menus, 3px from the edge of the bar. */
void ZineMenuBar::draw() {
    draw_box();
    if (!menu()) return;
    int left = x() + 3, title = 0;
    for (const Fl_Menu_Item* item = menu()->first(); item->text; item = item->next()) {
        const int width = item->measure(nullptr, this) + 12;
        if (title++ == raised && item->active()) edge_raised(left, y() + 1, width, h() - 2);
        item->draw(left, y() + 1, width, h() - 2, this);
        left = next_title(item, left);
    }
}

int ZineMenuBar::handle(int event) {
    if (event == FL_LEAVE || event == FL_PUSH || event == FL_SHORTCUT) rise(-1);
    if ((event != FL_ENTER && event != FL_MOVE) || !menu()) return Fl_Menu_Bar::handle(event);
    int left = x() + 3, title = 0;
    for (const Fl_Menu_Item* item = menu()->first(); item->text; item = item->next(), title++) {
        const int right = next_title(item, left);
        if (Fl::event_x() >= left && Fl::event_x() < right) break;
        left = right;
    }
    rise(title);
    return 1;
}

/* ─────────────────────────────────── public C API impl */

extern "C" {

void fltk_init(int w, int h, const char* title, const fltk_callbacks* callbacks) {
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

    /* One pixel out of the window, so the first title is 2px from its edge. */
    g_menubar = new ZineMenuBar(-1, 0, w + 1, menubar_h);
    g_menubar->box(FL_FLAT_BOX);
    g_menubar->menu_box(kMenuBox);
    g_menubar->textfont(FL_HELVETICA);
    g_menubar->textsize(font_size);
    g_menubar->textcolor(sys_menu_text);
    g_menubar->hide();

    g_canvas = new Fl_Box(0, 0, w, h);
    /* What shows until the guest paints: the button face, as on the web. */
    g_canvas->color(sys_face);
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
    /* FLTK exposes the tooltip as the canvas AT name, so it names the guest
       window the canvas holds (WCAG 4.1.2), as the web twin's set_title does.
       An empty title keeps the creation name. */
    if (g_canvas && title && title[0]) {
        char tip[576];
        snprintf(tip, sizeof(tip), "Zine guest application screen: %s", title);
        g_canvas->copy_tooltip(tip);
    }
}

void fltk_resize_window(int w, int h) {
    if (g_window) g_window->size(w, h + bar_h());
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

/* Menu under construction, as the flat array FLTK walks: a submenu title is
   followed by its entries and an entry without a label. Fl_Menu_::add() is not
   used because it reads '/' in a label as a path and merges equal labels. */
static Fl_Menu_Item* g_menu_build = nullptr;
static int g_menu_build_count = 0;
static int g_menu_build_cap = 0;

static void menu_push(const char* label, Fl_Callback* cb, int id, int flags, Fl_Labeltype look) {
    Fl_Menu_Item* item = grow(g_menu_build, g_menu_build_count, g_menu_build_cap);
    if (item) *item = {label ? strdup(label) : nullptr, 0, cb, (void*)(intptr_t)id, flags, (uchar)look, 0, 0, 0};
}

/* A separator after an entry is an entry of its own: FLTK's line would share the
   row of the entry. FLTK never selects a disabled entry. */
static void menu_push_rule(int flags) {
    if (flags & FLTK_MENU_DIVIDER) menu_push("-", nullptr, 0, FL_MENU_INACTIVE, kRuleLabel);
}

/* Stands the accelerators of a menu in one column (see draw_menu_label), those of
   its submenus in theirs, and returns the entry that ends it. */
static Fl_Menu_Item* align_accels(Fl_Menu_Item* first) {
    double widest = 0;
    Fl_Menu_Item* item = first;
    fl_font(FL_HELVETICA, font_size);
    for (; item->text; item++) {
        const char* tab = strchr(item->text, '\t');
        if (tab && fl_width(tab + 1) > widest) widest = fl_width(tab + 1);
        if (item->submenu()) item = align_accels(item + 1);
    }
    for (Fl_Menu_Item* own = first; own != item; own++) {
        own->labelsize_ = (Fl_Fontsize)(widest + 1);
        if (own->submenu()) own += own[1].size();
    }
    return item;
}

/* Ends the menu under construction and hands it to the caller, who releases it
   with free_menu. Null when out of memory. */
static Fl_Menu_Item* take_menu(void) {
    menu_push(nullptr, nullptr, 0, 0, kPlainLabel);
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
    emit(FLTK_EVT_MENU_CMD, (int)(intptr_t)data, 0);
}

void fltk_menu_item(const char* label, int id, int flags) {
    /* FLTK would flip an FL_MENU_TOGGLE entry when it is picked; in Win32 only
       the guest changes the mark, with CheckMenuItem. */
    menu_push(label, menu_bar_cb, id, (flags & FLTK_MENU_DISABLED) ? FL_MENU_INACTIVE : 0,
              (flags & FLTK_MENU_CHECKED) ? kCheckedLabel : kMenuLabel);
    menu_push_rule(flags);
}

/* A bit for each submenu under construction, the innermost lowest: a separator
   follows it. */
static unsigned g_menu_rules = 0;

void fltk_menu_submenu(const char* label, int flags) {
    menu_push(label, nullptr, 0, FL_SUBMENU | ((flags & FLTK_MENU_DISABLED) ? FL_MENU_INACTIVE : 0), kMenuLabel);
    g_menu_rules = g_menu_rules << 1 | ((flags & FLTK_MENU_DIVIDER) ? 1 : 0);
}

void fltk_menu_end_submenu(void) {
    menu_push(nullptr, nullptr, 0, 0, kPlainLabel);
    menu_push_rule((g_menu_rules & 1) ? FLTK_MENU_DIVIDER : 0);
    g_menu_rules >>= 1;
}

/* Shows or hides the bar. The client area keeps its size and the controls their
   place in it. */
static void show_menu_bar(bool show) {
    const int before = bar_h();
    if (show) g_menubar->show();
    else g_menubar->hide();
    const int moved = bar_h() - before;
    if (!moved) return;
    for (int i = 0; i < g_window->children(); i++) {
        Fl_Widget* w = g_window->child(i);
        if (w != g_menubar && w != g_canvas) w->position(w->x(), w->y() + moved);
    }
    g_window->size(g_window->w(), g_window->h() + moved);
}

/* What the bar shows. */
static Fl_Menu_Item* g_menu_shown = nullptr;

void fltk_menu_show_bar(void) {
    Fl_Menu_Item* items = take_menu();
    if (!g_menubar || !items) return free_menu(items);
    align_accels(items);
    for (Fl_Menu_Item* title = items; title->text; title += title->submenu() ? 1 + title[1].size() : 1) {
        if (title->labeltype_ == kRuleLabel) title->hide(); /* the bar has no separators */
        else title->labeltype_ = (uchar)kTitleLabel;
        title->labelsize_ = font_size;
    }
    g_menubar->menu(items);
    g_menubar->redraw();
    free_menu(g_menu_shown);
    g_menu_shown = items;
    show_menu_bar(items->first()->text != nullptr);
}

int fltk_menu_popup(int x, int y) {
    Fl_Menu_Item* items = take_menu();
    int id = 0;
    /* The bar lends its look and its window, which x and y are relative to. */
    if (g_menubar && items && items->text) {
        align_accels(items);
        const Fl_Menu_Item* picked = items->popup(x, y + bar_h(), nullptr, nullptr, g_menubar);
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
        if (!item->label() || item->labeltype_ == kRuleLabel) continue;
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
    if (i < 0 || g_menu_shown[i].submenu()) return;
    g_menu_shown[i].labeltype_ = (uchar)(checked ? kCheckedLabel : kMenuLabel);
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

enum Direction { kUp, kDown, kLeft, kRight };

/* A small button with an arrowhead of `rows` rows. Pressed, it is flat in a gray
   line and the arrowhead moves by a pixel. */
static void draw_arrow_button(int x, int y, int w, int h, Direction to, int rows, bool pressed) {
    fl_rectf(x, y, w, h, sys_face);
    if (pressed) draw_frame(x, y, w, h, sys_shadow, sys_shadow);
    else edge_window(x, y, w, h);
    const bool upright = to == kUp || to == kDown;
    const int across = 2 * rows - 1;
    x += (w - (upright ? across : rows)) / 2 + pressed;
    y += (h - (upright ? rows : across)) / 2 + pressed;
    for (int row = 0; row < rows; row++) {
        const int half = to == kUp || to == kLeft ? row : rows - 1 - row;
        if (upright) fl_rectf(x + rows - 1 - half, y + row, 2 * half + 1, 1, sys_text);
        else fl_rectf(x + row, y + rows - 1 - half, 1, 2 * half + 1, sys_text);
    }
}

static void era_scrollbar(Fl_Scrollbar& bar) {
    bar.box(kTrackBox);
    bar.slider(kThumbBox);
}
/* Draws the arrows of a scroll bar over FLTK's. */
static void draw_scroll_arrows(const Fl_Scrollbar& bar) {
    const bool flat = bar.type() == FL_HORIZONTAL;
    const int size = flat ? bar.h() : bar.w(), length = flat ? bar.w() : bar.h();
    if (!bar.visible() || length < 3 * size) return; /* FLTK leaves them out */
    for (int end = 0; end < 2; end++) {
        const int at = end ? length - size : 0;
        const int x = bar.x() + (flat ? at : 0), y = bar.y() + (flat ? 0 : at);
        const bool pressed = Fl::pushed() == &bar && g_press_x >= x && g_press_x < x + size && g_press_y >= y && g_press_y < y + size;
        draw_arrow_button(x, y, size, size, (Direction)((flat ? kLeft : kUp) + end), 4, pressed);
    }
}

/* A push button. The default one, or the one with the focus, has a black frame. */
class ZineButton : public Fl_Button {
public:
    bool is_default = false;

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
    const ZineButton* other = as<ZineButton>(Fl::focus());
    const int line = pressed || focused || (is_default && active_r() && !(other && other->window() == window()));
    fl_rectf(x(), y(), w(), h(), color());
    if (line) draw_frame(x(), y(), w(), h(), sys_frame, sys_frame);
    if (pressed) draw_frame(x() + 1, y() + 1, w() - 2, h() - 2, sys_shadow, sys_shadow);
    else edge_button(x() + line, y() + line, w() - 2 * line, h() - 2 * line);
    draw_label(x() + 2 + pressed, y() + 2 + pressed, w() - 4, h() - 4);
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

protected:
    void draw() override;

private:
    bool round;
};
ZineCheck::~ZineCheck() = default;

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
    draw_box();
    const bool held = Fl::pushed() == this && Fl::event_inside(this);
    const Fl_Color well = held || !active_r() ? sys_face : sys_window, mark = active_r() ? sys_window_text : sys_gray_text;
    const int size = round ? radio_w : check_w, top = y() + (h() - size) / 2;
    if (round) {
        for (int i = 0; i < size * size; i++) {
            const char c = kRadioWell[i];
            if (c != '.') fl_rectf(x() + i % size, top + i / size, 1, 1, c == ' ' ? well : (Fl_Color)(ink(c) & 0xFFFFFF00));
        }
        if (value()) {
            fl_rectf(x() + 5, top + 4, 2, 4, mark);
            fl_rectf(x() + 4, top + 5, 4, 2, mark);
        }
    } else {
        draw_edge_box<edge_well>(x(), top, size, size, well);
        if (value()) draw_check_mark(x() + 3, top + 3, mark);
    }
    if (!label() || !*label()) return;
    const int left = x() + check_text_x;
    draw_label(left, y(), x() + w() - left, h());
    if (Fl::focus() != this) return;
    const std::string shown = without_mnemonics(label());
    int text_w = 0, text_h = 0;
    fl_font(labelfont(), labelsize());
    fl_measure(shown.c_str(), text_w, text_h, 0);
    const int room = x() + w() - left + 1;
    draw_focus_dots(left - 1, y() + (h() - text_h) / 2, text_w + 2 < room ? text_w + 2 : room, text_h);
}

/* A box of text. FLTK's own insets a label at the left or the right by 3px. */
class ZineText : public Fl_Box {
public:
    int inset; /* between the edge of the box and the text */

    ZineText(Fl_Boxtype edge, int x, int y, int w, int h, const char* label, Fl_Align align, int inset_px = 0)
        : Fl_Box(edge, x, y, w, h, label), inset(inset_px) {
        era_text(this);
        this->align(align | FL_ALIGN_INSIDE | FL_ALIGN_CLIP);
    }
    ~ZineText() override;

protected:
    void draw() override;
};
ZineText::~ZineText() = default;
void ZineText::draw() {
    draw_box();
    const int dx = Fl::box_dx(box()) + inset, dy = Fl::box_dy(box());
    draw_label(x() + dx, y() + dy, w() - 2 * dx, h() - 2 * dy);
}

/* A group box: an etched line around the controls, with the caption in it. FLTK
   draws the window again under a box of no type whose caption changes. */
class ZineGroup : public Fl_Box {
public:
    ZineGroup(int x, int y, int w, int h, const char* label) : Fl_Box(FL_NO_BOX, x, y, w, h, label) { era_text(this); }
    ~ZineGroup() override;

protected:
    void draw() override;
};
ZineGroup::~ZineGroup() = default;
void ZineGroup::draw() {
    edge_etched(x(), y() + 6, w(), h() - 6);
    if (!label() || !*label()) return;
    int text_w = 0, text_h = 0;
    measure_label(text_w, text_h);
    fl_rectf(x() + 7, y(), text_w + 4, line_h, color());
    draw_label(x() + 9, y(), text_w, line_h, FL_ALIGN_LEFT);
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
            edge_button(left, y(), cell_w, h());
            draw_text(cell.c_str(), left + 6, y(), cell_w - 8, h() - 1, FL_ALIGN_LEFT, labelcolor());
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

    explicit ZineStatusBar(const char* label) : Fl_Box(FL_FLAT_BOX, 0, 0, 0, 0, label) { era_text(this); }
    ~ZineStatusBar() override;

protected:
    void draw() override;
};
ZineStatusBar::~ZineStatusBar() = default;
void ZineStatusBar::draw() {
    draw_box();
    const int count = panes.empty() ? 1 : (int)panes.size(), each = w() / count, top = y() + 2, height = h() - 2;
    for (int i = 0; i < count; i++) {
        const bool last = i == count - 1;
        const int left = x() + i * each, width = last ? x() + w() - left : each - 2;
        const char* text = panes.empty() ? label() : panes[(size_t)i].c_str();
        edge_sunken(left, top, width, height);
        if (text) draw_text(text, left + 5, top, width - (last ? 21 : 10), height, FL_ALIGN_LEFT, labelcolor());
    }
    /* Three ridges of the grip, each a white line above two gray ones. */
    const int right = x() + w() - 2, bottom = y() + h() - 2;
    for (int column = 0; column < 12; column++) {
        for (int row = 11 - column; row < 12; row++) {
            const int ridge = (column + row - 11) % 4;
            if (ridge < 3) fl_rectf(right - 11 + column, bottom - 11 + row, 1, 1, ridge ? sys_shadow : sys_hilight);
        }
    }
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

/* A trackbar: a pointed thumb on a channel, over eleven ticks. */
class ZineTrackbar : public Fl_Slider {
public:
    ZineTrackbar(int x, int y, int w, int h) : Fl_Slider(x, y, w, h) {
        type(FL_HORIZONTAL);
        box(FL_FLAT_BOX);
        color(sys_face);
        bounds(0, 100);
        value(0);
    }
    ~ZineTrackbar() override;
    int handle(int event) override;

protected:
    void draw() override;

private:
    /* The height handed to FLTK is thumb_h: it makes the thumb half as long, and
       one more. */
    int left() const { return x() + 8; }
    int top() const { return y() + (h() > 28 ? 4 : h() > thumb_h ? (h() - thumb_h) / 2 : 0); }
    int room() const { return w() - 16; }
};
ZineTrackbar::~ZineTrackbar() = default;

int ZineTrackbar::handle(int event) {
    if (event == FL_PUSH && Fl::visible_focus()) {
        Fl::focus(this);
        redraw();
    }
    return Fl_Slider::handle(event, left(), top(), room(), thumb_h);
}

void ZineTrackbar::draw() {
    draw_box();
    const int travel = room() - thumb_w;
    if (travel <= 0) return;
    const double span = maximum() - minimum();
    double part = span != 0.0 ? (value() - minimum()) / span : 0;
    part = part < 0 ? 0 : part > 1 ? 1 : part;
    edge_well(left(), top() + 8, room(), 4);
    for (int tick = 0; tick <= 10; tick++) {
        fl_rectf(left() + thumb_w / 2 + travel * tick / 10, top() + thumb_h + 1, 1, 4, labelcolor());
    }
    const int thumb = left() + (int)(part * travel + 0.5);
    for (int row = 0; row < thumb_h; row++) {
        /* Sixteen full rows, then a point */
        const int in = row < 16 ? 0 : row - 15, width = thumb_w - 2 * in, line = top() + row;
        fl_rectf(thumb + in, line, width, 1, row ? sys_face : sys_hilight);
        if (row && width > 2) fl_rectf(thumb + in + width - 2, line, 1, 1, sys_shadow);
        fl_rectf(thumb + in, line, 1, 1, sys_hilight);
        fl_rectf(thumb + in + width - 1, line, 1, 1, sys_dk_shadow);
    }
    if (Fl::focus() == this) draw_focus_dots(x(), y(), w(), h());
}

/* An up-down control: a field with two arrows in its right end. In a control as
   narrow as the arrows only they show. */
class ZineSpinner : public Fl_Spinner {
public:
    ZineSpinner(int x, int y, int w, int h) : Fl_Spinner(x, y, w, h) {
        era_well(this);
        input_.box(FL_FLAT_BOX);
        range(0, 100);
        value(0);
        layout();
    }
    ~ZineSpinner() override;
    int handle(int event) override;
    void resize(int x, int y, int w, int h) override;

protected:
    void draw() override;

private:
    bool narrow() const { return w() < 2 * scrollbar_w; }
    void layout();
};
ZineSpinner::~ZineSpinner() = default;

void ZineSpinner::layout() {
    const int edge = narrow() ? 0 : 2, arrow_w = narrow() ? w() : scrollbar_w, half = h() / 2;
    const int left = x() + w() - edge - arrow_w;
    input_.resize(x() + 2, y() + 2, narrow() ? 0 : w() - scrollbar_w - 4, h() - 4);
    up_button_.resize(left, y() + edge, arrow_w, half - edge);
    down_button_.resize(left, y() + half, arrow_w, h() - half - edge);
}
void ZineSpinner::resize(int x, int y, int w, int h) {
    Fl_Spinner::resize(x, y, w, h);
    layout();
}
int ZineSpinner::handle(int event) {
    /* The arrow keys need the focus, which has no field to go to. */
    if (narrow() && (event == FL_FOCUS || event == FL_UNFOCUS)) {
        redraw();
        return 1;
    }
    return Fl_Spinner::handle(event);
}
void ZineSpinner::draw() {
    if (!narrow()) Fl_Group::draw();
    const Fl_Repeat_Button* const arrows[] = {&up_button_, &down_button_};
    for (int i = 0; i < 2; i++) {
        const Fl_Button* b = arrows[i];
        draw_arrow_button(b->x(), b->y(), b->w(), b->h(), i ? kDown : kUp, 3, b->value() != 0);
    }
    if (narrow() && contains(Fl::focus())) draw_focus_dots(x() + 2, y() + 2, w() - 4, h() - 4);
}

/* A list box, a list view or a tree view, which here is one level of items on a
   dotted line. */
class ZineList : public Fl_Hold_Browser {
public:
    enum Kind { kBox, kView, kTree };

    ZineList(int x, int y, int w, int h, Kind which = kBox) : Fl_Hold_Browser(x, y, w, h), kind(which) {
        era_well(this);
        era_scrollbar(scrollbar);
        era_scrollbar(hscrollbar);
        format_char(0); /* an '@' in an item is text */
    }
    ~ZineList() override;

protected:
    void draw() override;
    void item_draw(void* item, int x, int y, int w, int h) const override;
    int item_height(void*) const override { return row_h(); }
    int incr_height() const override { return row_h(); }
    int item_width(void* item) const override { return text_x() + text_w(item) + 3; }

private:
    int row_h() const { return kind == kBox ? list_row_h : kind == kView ? view_row_h : tree_row_h; }
    int text_x() const { return kind == kBox ? 2 : kind == kView ? 4 : tree_branch_w + 3; }
    int text_w(void* item) const {
        fl_font(textfont(), textsize());
        return (int)fl_width(item_text(item)) + 1;
    }
    Kind kind;
};
ZineList::~ZineList() = default;

void ZineList::item_draw(void* item, int left, int top, int width, int height) const {
    const bool selected = item_selected(item) != 0;
    if (kind == kTree) {
        /* Only the name is selected; FLTK has filled the row. */
        fl_rectf(left, top, width, height, color());
        if (selected) fl_rectf(left + tree_branch_w, top, text_w(item) + 6, height, selection_color());
        fl_color(sys_shadow);
        for (int i = 0; i < (item_next(item) ? height : height / 2 + 1); i += 2) fl_rectf(left + 9, top + i, 1, 1);
        for (int i = 2; i < 10; i += 2) fl_rectf(left + 9 + i, top + height / 2, 1, 1);
    }
    draw_text(item_text(item), left + text_x(), top, width - text_x(), height, FL_ALIGN_LEFT, selected ? sys_sel_text : textcolor(), active_r());
}

void ZineList::draw() {
    Fl_Hold_Browser::draw();
    draw_scroll_arrows(scrollbar);
    draw_scroll_arrows(hscrollbar);
    if (Fl::focus() != this || !value()) return;
    /* The focus is dotted on the row, over the lines FLTK drew around it. */
    void* item = item_at(value());
    int left, top, width, height;
    bbox(left, top, width, height);
    fl_push_clip(left, top, width, height);
    const int line = top + (value() - 1) * row_h() - vposition();
    fl_rectf(left, line, width, row_h(), selection_color());
    item_draw(item, left - hposition(), line, width + hposition(), row_h());
    if (kind == kTree) draw_focus_dots(left - hposition() + tree_branch_w, line, text_w(item) + 6, row_h(), sys_sel_focus);
    else draw_focus_dots(left, line, width, row_h(), sys_sel_focus);
    fl_pop_clip();
}

/* A tab control. The selected tab is 2px larger on every
   side, covers its neighbors and opens into the page. */
class ZineTabs : public Fl_Tabs {
public:
    ZineTabs(int x, int y, int w, int h) : Fl_Tabs(x, y, w, h) {
        era_text(this);
        box(FL_UP_BOX);
        color(sys_face);
        selection_color(sys_face);
    }
    ~ZineTabs() override;

protected:
    void draw() override;
    void draw_tab(int x1, int x2, int w, int h, Fl_Widget* page, int flags, int which) override;
};
ZineTabs::~ZineTabs() = default;

void ZineTabs::draw_tab(int left, int right, int, int, Fl_Widget* page, int, int) {
    const bool selected = page == value();
    const int grow_by = selected ? 2 : 0;
    const int l = left - grow_by, w = right - left + 2 * grow_by, t = y() + 2 - grow_by, h = tab_strip_h + 2 * grow_by - 2;
    fl_rectf(l + 1, t + 1, w - 3, h - 1, sys_face);
    fl_rectf(l, t + 2, 1, h - 2, sys_hilight);
    fl_rectf(l + 1, t + 1, 1, 1, sys_hilight);
    fl_rectf(l + 2, t, w - 4, 1, sys_hilight);
    fl_rectf(l + w - 2, t + 1, 1, 1, sys_dk_shadow);
    fl_rectf(l + w - 2, t + 2, 1, h - 2, sys_shadow);
    fl_rectf(l + w - 1, t + 2, 1, h - 2, sys_dk_shadow);
    draw_text(page->label(), l, t, w, selected ? 21 : 20, FL_ALIGN_CENTER, labelcolor());
    if (selected && Fl::focus() == this) draw_focus_dots(l + 4, t + 4, w - 8, h - 7);
}
void ZineTabs::draw() {
    Fl_Tabs::draw();
    if (!children()) return draw_box();
    /* FLTK clips the tabs to the strip; the selected one covers the edge of the page too. */
    for (int i = 0; i < children() && i < tab_count; i++) {
        if (child(i) == value()) draw_tab(x() + tab_pos[i], x() + tab_pos[i + 1], 0, 0, child(i), 0, 0);
    }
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

/* A choice that owns its entries, taken from the menu under construction. */
class ZineChoice : public Fl_Choice {
public:
    ZineChoice(int x, int y, int w, int h) : Fl_Choice(x, y, w, h) {
        era_well(this);
        menu_box(kListBox);
    }
    ~ZineChoice() override;
    int handle(int event) override;
    void take_entries();
    /* Selects the entry that reads `text`. */
    void select(const char* text);

protected:
    void draw() override;

private:
    void drop();
    Fl_Menu_Item* entries = nullptr;
    bool dropped = false;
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
void ZineChoice::draw() {
    draw_box();
    const bool focused = Fl::focus() == this && !dropped;
    const int left = x() + 3, top = y() + 3, width = w() - scrollbar_w - 6, height = h() - 6;
    if (focused) fl_rectf(left, top, width, height, selection_color());
    if (mvalue()) draw_text(mvalue()->text, left + 1, top, width - 2, height, FL_ALIGN_LEFT, focused ? sys_sel_text : textcolor(), active_r());
    if (focused) draw_focus_dots(left, top, width, height, sys_sel_focus);
    draw_arrow_button(x() + w() - scrollbar_w - 2, y() + 2, scrollbar_w, h() - 4, kDown, 4, dropped);
}
int ZineChoice::handle(int event) {
    const bool space = event == FL_KEYBOARD && Fl::event_key() == ' ' && !(Fl::event_state() & (FL_SHIFT | FL_CTRL | FL_ALT | FL_META));
    if ((event != FL_PUSH && !space) || !menu() || !menu()->text) return Fl_Choice::handle(event);
    if (Fl::visible_focus()) Fl::focus(this);
    drop();
    return 1;
}
/* Opens the list under the field, or above it where the screen ends. */
void ZineChoice::drop() {
    const int list_h = (size() - 1) * list_row_h + 1;
    int top = y() + h();
    if (value() >= 0) {
        int screen_x, screen_y, screen_w, screen_h;
        Fl::screen_work_area(screen_x, screen_y, screen_w, screen_h, window()->x_root() + x(), window()->y_root() + y());
        const int above = y() - list_h;
        if (window()->y_root() + top + list_h > screen_y + screen_h && window()->y_root() + above >= screen_y) top = above;
        /* FLTK puts the current entry over the middle of the box it is given. */
        top += 1 + value() * list_row_h - (h() - list_row_h) / 2;
    } else {
        top = y();
    }
    dropped = true;
    redraw();
    Fl_Widget_Tracker alive(this);
    const Fl_Menu_Item* chosen = menu()->pulldown(x(), top, w(), h(), mvalue(), this);
    if (alive.deleted()) return;
    dropped = false;
    redraw();
    if (chosen) picked(chosen);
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
    return is_button || !(strstr(cls, "Button") || strstr(cls, "Static")) ? text : without_mnemonics(text);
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
        const bool is_check = bs_type == 2 || bs_type == 3; /* BS_CHECKBOX, BS_AUTOCHECKBOX */
        const bool is_radio = bs_type == 4 || bs_type == 9; /* BS_RADIOBUTTON, BS_AUTORADIOBUTTON */
        Fl_Widget* b;
        if (bs_type == 7) {
            b = new ZineGroup(x, cy, w, h, label); /* BS_GROUPBOX */
        } else if (is_check || is_radio) {
            b = new ZineCheck(x, cy, w, h, label, is_radio);
        } else {
            ZineButton* push = new ZineButton(x, cy, w, h, label);
            push->is_default = bs_type == 1; /* BS_DEFPUSHBUTTON */
            b = push;
        }
        b->callback(ctrl_cb);
        wid = b;
    } else if (strstr(cls, "SysTabControl32")) {
        ZineTabs* tabs = new ZineTabs(x, cy, w, h);
        /* FLTK exposes the tooltip as the AT name; a tab strip without one
           is announced as bare "tabs" (WCAG 4.1.2). */
        tabs->tooltip(label[0] ? label : "Tabs");
        tabs->callback(ctrl_cb);
        wid = tabs;
    } else if (strstr(cls, "Edit")) {
        Fl_Input* in = (style & 4) ? new Fl_Multiline_Input(x, cy, w, h) : new Fl_Input(x, cy, w, h); /* ES_MULTILINE */
        if (style & 0x20) in->type(FL_SECRET_INPUT); /* ES_PASSWORD */
        era_well(in, kEditBox);
        in->value(label);
        in->maximum_size(512); /* what the guest's edit control holds */
        if (style & 0x800) { /* ES_READONLY */
            in->readonly(1);
            in->color(sys_face);
        }
        in->callback(edit_ctrl_cb);
        in->when(FL_WHEN_CHANGED);
        in->tooltip(caption ? caption : "Text input");
        wid = in;
    } else if (strstr(cls, "ListBox") || strstr(cls, "SysListView32") || strstr(cls, "SysTreeView32")) {
        ZineList* lb = new ZineList(x, cy, w, h, strstr(cls, "ListBox") ? ZineList::kBox
                                                 : strstr(cls, "List") ? ZineList::kView : ZineList::kTree);
        lb->tooltip(caption ? caption : label[0] ? label : (strstr(cls, "SysTreeView32") ? "Tree" : "List"));
        lb->callback(ctrl_cb);
        wid = lb;
    } else if (strstr(cls, "ComboBox")) {
        /* The height of a combo with a drop-down includes the open list. */
        const bool drops = (style & 3) != 1; /* CBS_SIMPLE */
        ZineChoice* c = new ZineChoice(x, cy, w, drops && h > combo_h ? combo_h : h);
        c->tooltip(caption ? caption : "List");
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
        ZineTrackbar* sl = new ZineTrackbar(x, cy, w, h);
        /* Same tooltip-as-name pattern as the font/print fields (WCAG 4.1.2). */
        sl->tooltip(label[0] ? label : "Slider");
        sl->callback(ctrl_cb);
        wid = sl;
    } else if (strstr(cls, "msctls_updown32")) {
        ZineSpinner* sp = new ZineSpinner(x, cy, w, h);
        sp->tooltip(label[0] ? label : "Value");
        sp->callback(ctrl_cb);
        wid = sp;
    } else if (strstr(cls, "SysDateTimePick32")) {
        /* The date text is the guest's current value, not a name, so the
           tooltip is "Date" (WCAG 4.1.2), like the web pick's fallback. */
        ZineText* dt = new ZineText(FL_DOWN_BOX, x, cy, w, h, label[0] ? label : "2000-01-01", FL_ALIGN_LEFT, 2);
        dt->color(sys_window);
        dt->labelcolor(sys_window_text);
        dt->tooltip("Date");
        wid = dt;
    } else if (strstr(cls, "SysHeader32")) {
        wid = new ZineHeader(x, cy, w, h, label);
    } else {
        /* An unknown control shows its text or, without one, a frame. */
        const bool is_static = strstr(cls, "Static") != nullptr;
        const unsigned type = is_static ? style & 0x1F : label[0] ? 0 : 0x12;
        if (type == 3) { /* SS_ICON: the icon of the program */
            wid = new ZineText(FL_FLAT_BOX, x, cy, w, h, "", FL_ALIGN_TOP_LEFT);
            wid->image(g_app_icon);
        } else if (type == 14) { /* SS_BITMAP */
            wid = new ZineText(FL_THIN_DOWN_FRAME, x, cy, w, h, "", 0);
        } else if (type == 0x10) { /* SS_ETCHEDHORZ: the top line of the frame */
            wid = new ZineText(FL_THIN_DOWN_FRAME, x, cy, w, 2, "", 0);
        } else if (type == 0x11) { /* SS_ETCHEDVERT: its left line */
            wid = new ZineText(FL_THIN_DOWN_FRAME, x, cy, 2, h, "", 0);
        } else if (type == 0x12) { /* SS_ETCHEDFRAME */
            wid = new ZineText(FL_ENGRAVED_FRAME, x, cy, w, h, "", 0);
        } else {
            /* SS_CENTER, SS_RIGHT; words wrap where the box has room for a second line */
            const Fl_Align side = type == 1 ? 0 : type == 2 ? FL_ALIGN_RIGHT : FL_ALIGN_LEFT;
            const Fl_Align wrap = h >= 26 ? FL_ALIGN_WRAP : 0;
            wid = new ZineText(FL_FLAT_BOX, x, cy, w, h, label, FL_ALIGN_TOP | side | wrap);
        }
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
    make_control(g_window, cls, id, x, y + bar_h(), w, h, style, text)->redraw();
}

/* The bar has panes of equal width, but for the last, which takes the rest, as
 * set_statusbar_parts in app.js. With no panes, part 0 is the text of the bar. */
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

void fltk_statusbar_set_parts(int count) {
    ZineStatusBar* bar = find_statusbar();
    if (!bar) return;
    bar->copy_label(nullptr);
    bar->panes.assign((size_t)(count > 0 ? count : 0), std::string());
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
    const bool is_button = as<ZineButton>(w) || as<ZineCheck>(w);
    const std::string label = ctrl_text(e->cls, is_button, text);
    /* Route by kind, as the web path does (app.js update_control_text): the text
       of a value control is its value, not the tooltip name a screen reader
       speaks (WCAG 4.1.2), and Win32 keeps the text of a list or a tab control
       but never draws it. */
    if (as<ZineList>(w) || as<ZineTabs>(w) || as<ZineProgress>(w)) return;
    if (as<ZineTrackbar>(w) || as<ZineSpinner>(w)) {
        char* end = nullptr;
        const long v = strtol(text, &end, 10);
        if (end != text && !*end) fltk_update_control_value(id, (int)v);
        return;
    }
    Fl_Input* in = as<Fl_Input>(w);
    if (!in) in = as<Fl_Multiline_Input>(w);
    if (in) {
        in->value(label.c_str());
        return;
    }
    int year, month, day;
    if (strstr(e->cls, "SysDateTimePick32") && sscanf(text, "%4d-%2d-%2d", &year, &month, &day) != 3) return;
    if (ZineChoice* ch = as<ZineChoice>(w)) {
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
    if (Fl_Progress* p = as<ZineProgress>(w)) {
        p->value((float)value);
        name_progress(p);
    }
    if (Fl_Slider* sl = as<ZineTrackbar>(w)) sl->value(value);
    if (Fl_Spinner* sp = as<ZineSpinner>(w)) sp->value(value);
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
    ZineButton* ok = nullptr;
    ZineButton* cancel = nullptr;
    ZineText* error = nullptr;    /* see add_error_slot */
    Fl_Input* refused = nullptr; /* the field it is about */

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
    color(sys_face);
    callback([](Fl_Widget* self, void*) { ((ZineDialog*)self)->dismiss(); });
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
        /* In a multiline field Enter is a line break. */
        if (!as<Fl_Multiline_Input>(Fl::focus()) && run_button(push ? push : ok)) return 1;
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
static void add_error_slot(ZineDialog* win, int x, int y, int w) {
    win->error = new ZineText(FL_FLAT_BOX, x, y, w, line_h, "", FL_ALIGN_LEFT);
    win->error->labelcolor(sys_error);
}

static void clear_field_error(Fl_Widget* field, void*) {
    ZineDialog* win = dialog_of(field);
    win->error->label("");
    if (win->refused) win->refused->box(kEditBox);
    if (win->refused) win->refused->redraw();
    win->refused = nullptr;
}
static void field_error(Fl_Input* bad, const char* msg) {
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
static Fl_Input* add_field(int x, int y, int w, const char* name, const char* value) {
    Fl_Input* in = new Fl_Input(x, y, w, edit_h);
    era_well(in, kEditBox);
    in->tooltip(name);
    in->value(value);
    in->callback(clear_field_error);
    in->when(FL_WHEN_CHANGED);
    return in;
}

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

/* The MB_ICON* bits of the next message box. */
static int g_message_icon = 0;
void fltk_message_box_icon(int icon) { g_message_icon = icon; }

/* The picture of a message box, or null when it has none. */
static Fl_RGB_Image* message_picture(int icon) {
    static const char* const rows[] = {kErrorPicture, kQuestionPicture, kWarningPicture, kInfoPicture};
    static Fl_RGB_Image* made[] = {nullptr, nullptr, nullptr, nullptr};
    const int i = (icon >> 4 & 0xF) - 1;
    if (i < 0 || i > 3) return nullptr;
    if (!made[i]) made[i] = new_picture(rows[i], icon_size);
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
    const int most_w = Fl::w() < message_w + 80 ? Fl::w() - 80 : message_w, most_h = Fl::h() < message_h + 100 ? Fl::h() - 100 : message_h;

    fl_font(FL_HELVETICA, font_size);
    int each_w = button_w;
    for (int i = 0; i < n; i++) {
        const int label_w = (int)fl_width(labels[i]) + 20;
        if (label_w > each_w) each_w = label_w;
    }
    int text_w = 0, text_h = 0;
    fl_measure(text, text_w, text_h, 0);
    if (text_w > most_w) {
        text_w = most_w;
        fl_measure(text, text_w, text_h, 0);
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
    ZineScroll body(text_x, dialog_margin + (row_h - body_h) / 2, body_w, body_h);
    ZineText message(FL_NO_BOX, body.x(), body.y(), text_w + 2, text_h, text, FL_ALIGN_TOP_LEFT | FL_ALIGN_WRAP);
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

static unsigned chosen_color(void) {
    const auto channel = [](double v) { return (unsigned)(v * 255.0 + 0.5); };
    return channel(g_color_chooser->r()) << 16 | channel(g_color_chooser->g()) << 8 | channel(g_color_chooser->b());
}
static void show_chosen_color(Fl_Widget*, void*) {
    g_color_basic->show_color(chosen_color());
    g_color_sample->color((Fl_Color)(chosen_color() << 8));
    g_color_sample->redraw();
}
static void choose_color(unsigned rgb) {
    g_color_chooser->rgb((rgb >> 16 & 0xFF) / 255.0, (rgb >> 8 & 0xFF) / 255.0, (rgb & 0xFF) / 255.0);
}

void fltk_open_color_dialog(unsigned initial) {
    const int right = dialog_margin + 200 + 18, top = 31;
    ZineDialog* win = new_host_dialog(right + 210 + dialog_margin, 201, "Color");
    add_caption(dialog_margin, dialog_margin, 200, "Basic colors:");
    g_color_basic = new ZineSwatches(dialog_margin + 2, top);
    g_color_basic->tooltip("Basic colors");
    g_color_basic->callback([](Fl_Widget* w, void*) {
        const int chosen = ((ZineSwatches*)w)->chosen;
        choose_color(basic_colors[chosen]);
        show_chosen_color(w, nullptr);
        ((ZineSwatches*)w)->chosen = chosen; /* two pairs of wells have the same color */
    });
    add_caption(right, dialog_margin, 200, "Custom color:");
    g_color_chooser = new Fl_Color_Chooser(right, top, 210, 125);
    /* FLTK exposes the tooltip as the AT name; an unnamed chooser is
       announced bare, with no word for what it picks (WCAG 4.1.2). */
    g_color_chooser->tooltip("Color");
    g_color_chooser->callback(show_chosen_color);
    g_color_chooser->mode(1); /* channels from 0 to 255 */
    /* The chooser's own list of notations has FLTK's look, so another one stands
       over the three fields. */
    ZineChoice* notation = new ZineChoice(right + 152, top, 58, edit_h);
    for (const char* name : {"rgb", "byte", "hex", "hsv"}) menu_push(name, nullptr, 0, 0, kListLabel);
    notation->take_entries();
    notation->value(1);
    notation->tooltip("Notation");
    notation->callback([](Fl_Widget* w, void*) { g_color_chooser->mode(((ZineChoice*)w)->value()); });
    int line = top;
    for (int i = 0; i < g_color_chooser->children(); i++) {
        Fl_Widget* part = g_color_chooser->child(i);
        if (as<Fl_Choice>(part)) part->hide();
        Flcc_Value_Input* channel = as<Flcc_Value_Input>(part);
        if (!channel) continue;
        line += 34;
        era_well(channel, kEditBox);
        channel->resize(right + 152, line, 58, line == top + 102 ? 23 : edit_h);
    }
    add_field_caption(dialog_margin, 168, 36, "Color:");
    g_color_sample = new ZineText(FL_DOWN_BOX, dialog_margin + 38, 167, 64, button_h, "", 0);
    choose_color(initial); /* 0x00RRGGBB */
    show_chosen_color(nullptr, nullptr);
    add_confirm_cancel(win, "OK", [](Fl_Widget* w, void*) {
        emit(FLTK_EVT_COLOR_SEL, (int)chosen_color(), 0);
        dialog_of(w)->close();
    });
    show_host_dialog(win, g_color_basic);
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
    ZineList* lb = as<ZineList>(wid);
    ZineChoice* ch = as<ZineChoice>(wid);
    ZineTabs* tabs = as<ZineTabs>(wid);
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
        if (ch) menu_push(line.c_str(), nullptr, 0, 0, kListLabel);
        if (tabs) {
            Fl_Group* g = new Fl_Group(tabs->x(), tabs->y() + tab_strip_h, tabs->w(), tabs->h() - tab_strip_h);
            g->copy_label(line.c_str());
            era_text(g);
            g->color(sys_face);
            g->selection_color(sys_face);
            tabs->add(g);
            g->end();
        }
    }
    if (ch) ch->take_entries();
    wid->redraw();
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
    if (Fl_Spinner* sp = as<ZineSpinner>(w)) {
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
// rounds (Math.round in app.js). A bare (int) cast would truncate: a 10-unit
// control would land at 17px here and 18px on the web path (10 * 1.75 = 17.5).
// Round to nearest, half away from zero for negative origins, matching the web
// path and MapDialogRect.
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
                             const char* text, unsigned style) {
    if (g_window) make_dialog_control(g_window, bar_h(), cls, id, x, y, cx, cy, style, text)->redraw();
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
    if (!g_window || img.fail()) return;
    g_window->icon(&img);
    /* A static that shows it goes on showing the old one, so that one stays. */
    g_app_icon = (Fl_RGB_Image*)img.copy(img.w() > icon_size ? icon_size : img.w(), img.h() > icon_size ? icon_size : img.h());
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
struct FontColumn { Fl_Input* in; ZineList* list; };
static FontColumn g_font_face, g_font_style, g_font_size;
static ZineText* g_font_sample = nullptr;

static const char* const kFontStyles[] = {"Regular", "Italic", "Bold", "Bold Italic"}; /* bit 0 is italic, bit 1 bold */

static NumberField font_size_field(void) { return {g_font_size.in, "Size", 1, 72}; }

/* The index into kFontStyles of the style named in the dialog, or -1. */
static int font_style(void) {
    for (int i = 0; i < 4; i++) if (strcasecmp(g_font_style.in->value(), kFontStyles[i]) == 0) return i;
    return -1;
}

static void show_font_sample(void) {
    const int style = font_style() < 0 ? 0 : font_style(), italic = style & 1, bold = style >> 1;
    const Fl_Font font = find_font(g_font_face.in->value(), bold, italic);
    g_font_sample->labelfont(font >= 0 ? font : FL_HELVETICA + (bold ? FL_BOLD : 0) + (italic ? FL_ITALIC : 0));
    int points = 0;
    if (parse_number(font_size_field(), &points)) g_font_sample->labelsize((points * 96 + 36) / 72); /* in pixels, at 96 dpi */
    g_font_sample->redraw();
}

/* Selects the line of the list that reads as the field, if one does. */
static void match_line(const FontColumn& column) {
    column.list->deselect();
    for (int i = 1; i <= column.list->size(); i++) {
        if (strcasecmp(column.list->text(i), column.in->value()) != 0) continue;
        column.list->value(i);
        if (!column.list->displayed(i)) column.list->topline(i > 3 ? i - 3 : 1);
        return;
    }
}

static void add_font_column(FontColumn& column, int x, int w, const char* caption, const char* name, const char* value) {
    add_caption(x, dialog_margin, w, caption);
    column.in = add_field(x, 25, w, name, value);
    column.in->callback([](Fl_Widget* field, void* own) {
        clear_field_error(field, nullptr);
        match_line(*(const FontColumn*)own);
        show_font_sample();
    }, &column);
    column.list = new ZineList(x, 44, w, 95);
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
    ZineDialog* win = new_host_dialog(435, 246, "Font");
    char points[16];
    snprintf(points, sizeof(points), "%d", size < 1 ? 10 : size > 72 ? 72 : size);
    /* A face this host lacks stays the answer unless the user picks another. */
    add_font_column(g_font_face, dialog_margin, 150, "Font:", "Font", face);
    add_font_column(g_font_style, 171, 100, "Font style:", "Font style", kFontStyles[(bold ? 2 : 0) + (italic ? 1 : 0)]);
    add_font_column(g_font_size, 281, 56, "Size:", "Size", points);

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

    add_confirm_cancel(win, 349, 25, 0, button_h + 4, "OK", [](Fl_Widget* w, void*) {
        if (!g_font_face.in->value()[0]) { field_error(g_font_face.in, "Type a font name."); return; }
        const int style = font_style();
        if (style < 0) { field_error(g_font_style.in, "Choose a style: Regular, Italic, Bold, Bold Italic."); return; }
        int chosen = 0;
        if (!read_number(font_size_field(), &chosen)) return;
        g_cb.font(g_font_face.in->value(), chosen, style >> 1, style & 1);
        dialog_of(w)->close();
    });
    add_group(dialog_margin, 147, 326, 71, "Sample");
    g_font_sample = new ZineText(FL_THIN_DOWN_BOX, dialog_margin + group_side, 147 + group_top, 310, 46, "AaBbYyZz", FL_ALIGN_CENTER);
    add_error_slot(win, dialog_margin, 222, 326);

    match_line(g_font_face);
    match_line(g_font_style);
    match_line(g_font_size);
    show_font_sample();
    show_host_dialog(win, g_font_face.in);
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
    const int top = bar_h(), w = g_window->w(), h = g_window->h() - top;
    g_edit_input = multiline ? new Fl_Multiline_Input(0, top, w, h) : new Fl_Input(0, top, w, h);
    g_window->add(g_edit_input);
    era_well(g_edit_input);
    /* As #edit-control of win2k.css, in --font-mono. */
    g_edit_input->textfont(FL_COURIER);
    g_edit_input->textsize(mono_size);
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
    if (g_edit_input) { g_edit_input->resize(x, y + bar_h(), w, h); g_window->redraw(); }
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
    const int w = 300, in = dialog_margin + group_side;
    ZineDialog* win = new_host_dialog(w + 2 * dialog_margin, 189, "Print");

    add_group(dialog_margin, dialog_margin, w, 66, "Print range");
    const int range = dialog_margin + group_top, count = 85 + group_top;
    add_field_caption(in, range, 32, "From:");
    g_print_from = add_number(in + 38, range, 48, "From page", from_page, lo, hi);
    add_field_caption(in + 104, range, 20, "To:");
    g_print_to = add_number(in + 128, range, 48, "To page", to_page < from_page ? from_page : to_page, lo, hi);
    char limits[80];
    snprintf(limits, sizeof(limits), "Enter page numbers from %d to %d.", lo, hi);
    add_caption(in, range + edit_h + dialog_gap, w - 2 * group_side, limits);

    add_group(dialog_margin, 85, w, 46, "Copies");
    add_field_caption(in, count, 98, "Number of copies:");
    g_print_copies = add_number(in + 104, count, 48, "Copies", copies, 1, 999);

    add_error_slot(win, dialog_margin, 136, w);
    add_confirm_cancel(win, "Print", [](Fl_Widget* button, void*) {
        int from, to, sets;
        if (!read_number(g_print_from, &from) || !read_number(g_print_to, &to)) return;
        if (to < from) { field_error(g_print_to.in, "The \"To\" page cannot be before the \"From\" page."); return; }
        if (!read_number(g_print_copies, &sets)) return;
        g_cb.print(from, to, sets);
        dialog_of(button)->close();
    });
    show_host_dialog(win, g_print_from.in);
}

/* ─────────────────────────────── find / replace dialog (modeless) */

static Fl_Input* g_find_input = nullptr;
static Fl_Input* g_repl_input = nullptr;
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

    add_field_caption(dialog_margin, dialog_margin, field - dialog_margin, "Find what:");
    g_find_input = add_field(field, dialog_margin, field_w, "Find what", find_text);
    add_error_slot(g_find_window, field, 34, field_w);
    g_repl_input = nullptr;
    g_find_up = nullptr;
    if (is_replace) {
        add_field_caption(dialog_margin, 49, field - dialog_margin, "Replace with:");
        g_repl_input = add_field(field, 49, field_w, "Replace with", replace_text);
    }
    g_find_match = add_check(dialog_margin, 78, 120, "Match case", false);
    if (!is_replace) {
        const int group = right - 10 - 126;
        add_group(group, 50, 126, 41, "Direction");
        g_find_up = add_check(group + group_side, 50 + group_top, 44, "Up", false, true);
        add_check(group + group_side + 50, 50 + group_top, 56, "Down", true, true);
    }

    int y = dialog_margin;
    const auto add = [&](const char* label, const char* action) {
        ZineButton* b = add_button(right, y, button_w, label, find_cb, (void*)action);
        y += button_h + 4;
        return b;
    };
    g_find_window->ok = add("Find Next", "find_next");
    g_find_window->ok->is_default = true;
    if (is_replace) {
        add("Replace", "replace");
        add("Replace All", "replace_all");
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
    for (int line = 4; line < text_h - 2; line += 3) fl_rectf(left + inset[0] + 3, top + inset[1] + line, text_w - 6, 1, sys_shadow);
}

void fltk_open_page_setup_dialog(int left, int top, int right, int bottom, int paper_w, int paper_h, int orientation, const char* units) {
    /* The dialog does not change the paper; US Letter when the guest names none. */
    g_ps_paper_w = paper_w > 0 ? paper_w : 8500;
    g_ps_paper_h = paper_h > 0 ? paper_h : 11000;
    const int w = 340, in = dialog_margin + group_side;
    ZineDialog* win = new_host_dialog(w + 2 * dialog_margin, 320, "Page Setup");
    static ZinePage* page;
    page = new ZinePage(dialog_margin, dialog_margin, w, 110);

    add_group(dialog_margin, 129, w, 41, "Orientation");
    g_ps_landscape = add_check(in, 129 + group_top, 120, "Landscape", orientation != 0);
    g_ps_landscape->callback([](Fl_Widget*, void*) { page->redraw(); });

    /* The group names the unit, as the web twin does; margins typed without it
       are guesses at the guest's scale. */
    char margin_title[64];
    snprintf(margin_title, sizeof(margin_title), units[0] ? "Margins (%s)" : "Margins", units);
    add_group(dialog_margin, 178, w, 73, margin_title);
    static const char* const names[4][2] = {{"Left:", "Left margin"}, {"Top:", "Top margin"}, {"Right:", "Right margin"}, {"Bottom:", "Bottom margin"}};
    const int values[4] = {left, top, right, bottom};
    for (int i = 0; i < 4; i++) {
        const int x = i % 2 ? in + 128 : in, y = 178 + group_top + i / 2 * (edit_h + dialog_gap);
        add_field_caption(x, y, 46, names[i][0]);
        g_ps_margins[i] = add_number(x + 46, y, 64, names[i][1], values[i], 0, 999999);
        g_ps_margins[i].in->callback([](Fl_Widget* field, void*) {
            clear_field_error(field, nullptr);
            page->redraw();
        });
    }

    add_error_slot(win, dialog_margin, 256, w);
    add_confirm_cancel(win, "OK", [](Fl_Widget* button, void*) {
        int m[4];
        for (int i = 0; i < 4; i++) if (!read_number(g_ps_margins[i], &m[i])) return;
        g_cb.page_setup(m[0], m[1], m[2], m[3], g_ps_paper_w, g_ps_paper_h, g_ps_landscape->value());
        dialog_of(button)->close();
    });
    show_host_dialog(win, g_ps_margins[0].in);
}
