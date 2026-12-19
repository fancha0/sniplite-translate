/*
 * win_preferences.c
 *
 * Native Win32 window and input controls for the shared Preferences canvas.
 */

#include "win_platform.h"
#include "win_labels.h"
#include <assert.h>
#include <dwmapi.h>
#include <shellapi.h>
#include <shlobj.h>
#include <string.h>
#include <wchar.h>

/* Thin Win32 canvas host for the shared custom-drawn Preferences UI + 320ms ink ripple. */
#define PREFS_RIPPLE_TIMER_ID 91
#define PREFS_EXTRA_SLOTS 5

typedef struct {
    HWND hwnd;
    UINT action;
    WNDPROC edit_proc;
    HFONT font;
    UINT dpi;
} win_extra_field_t;

typedef struct {
    win_context_t *win;
    HBITMAP dib;
    HDC surface;
    uint32_t *pixels;
    int32_t w;
    int32_t h;
    bool timer_running, active, raised;
    HWND field;
    UINT field_id;
    WNDPROC edit_proc;
    HFONT field_font;
    UINT field_dpi;
    win_extra_field_t extras[PREFS_EXTRA_SLOTS];
    bool translate_key_checked;
    UINT translate_key_provider;
} win_prefs_canvas_t;

static win_prefs_canvas_t g_prefs;

bool win_prefs_active(void) {
    return g_prefs.active;
}

/* Monotonic timestamp in milliseconds using QPC for smooth 320ms ripple animation. */
static double win_prefs_now_ms(void) {
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    if (g_prefs.win != NULL && g_prefs.win->qpc_freq.QuadPart > 0) {
        return ((double)now.QuadPart * 1000.0) / (double)g_prefs.win->qpc_freq.QuadPart;
    }
    return (double)GetTickCount64();
}

static void field_reset(void);

/* Use the native folder browser and apply a changed selection immediately. */
static void choose_directory(uint32_t action) {
    HRESULT hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    BROWSEINFOW info = {0};
    info.hwndOwner = g_prefs.win->prefs_hwnd;
    info.ulFlags = BIF_RETURNONLYFSDIRS | BIF_NEWDIALOGSTYLE | BIF_EDITBOX;
    PIDLIST_ABSOLUTE folder = SHBrowseForFolderW(&info);
    if (folder) {
        wchar_t path[MAX_PATH];
        char utf8[MAX_PATH * 3];
        if (SHGetPathFromIDListW(folder, path) &&
            win_utf8(path, utf8, sizeof(utf8))) {
            if (action == 11) {
                if (!win_use_config_directory(path)) {
                    win_label_t text;
                    MessageBoxW(info.hwndOwner, win_label(text,
                                WL_COULD_NOT_CHANGE_THE_CONFIGURATION_FOLDER_THE_ORIGINAL_FILE_WAS_KEPT),
                                L"sniplite", MB_OK | MB_ICONWARNING);
                }
            } else if (snip_core_set_output_dir(action == SNIP_FIELD_RECORD, utf8)) field_reset();
            else MessageBeep(MB_ICONWARNING);
        }
        CoTaskMemFree(folder);
    }
    if (SUCCEEDED(hr)) CoUninitialize();
}

/* Let the native edit handle IME, selection, clipboard and horizontal scrolling. */
static void field_reset(void) {
    WCHAR value[1024];
    const char *text = snip_core_prefs_field_text();
    if (g_prefs.field && win_wide(text, value, ARRAYSIZE(value)))
        SetWindowTextW(g_prefs.field, value);
}

/* Keep feedback beside the field, clear of the caret and Apply button. */
static void field_notice_hwnd(HWND field, unsigned message, UINT stay) {
    RECT r;
    if (!field || !GetWindowRect(field, &r)) return;
    int gap = (r.bottom - r.top) * 2;
    win_label_t label;
    POINT at = {r.right, r.top - gap};
    win_notice_at(at, win_label(label, message), stay);
}

static void field_notice(unsigned message, UINT stay) {
    field_notice_hwnd(g_prefs.field, message, stay);
}

static int extra_slot(UINT action) {
    switch (action) {
        case SNIP_FIELD_TRANSLATE_URL: return 0;
        case SNIP_FIELD_TRANSLATE_MODEL: return 1;
        case SNIP_FIELD_TRANSLATE_KEY: return 2;
        case SNIP_FIELD_TRANSLATE_CUSTOM: return 3;
        case SNIP_FIELD_TRANSLATE_DEEPL_URL: return 4;
        default: return -1;
    }
}

static UINT extra_action(int slot) {
    static const UINT actions[PREFS_EXTRA_SLOTS] = {
        SNIP_FIELD_TRANSLATE_URL,
        SNIP_FIELD_TRANSLATE_MODEL,
        SNIP_FIELD_TRANSLATE_KEY,
        SNIP_FIELD_TRANSLATE_CUSTOM,
        SNIP_FIELD_TRANSLATE_DEEPL_URL,
    };
    return slot >= 0 && slot < PREFS_EXTRA_SLOTS ? actions[slot] : 0;
}

static const char *prefs_extra_text(UINT action) {
    UINT count = snip_core_prefs_field_count();
    for (UINT i = 0; i < count; i++) {
        if (snip_core_prefs_field_action_at(i) == action)
            return snip_core_prefs_field_text_at(i);
    }
    return "";
}

static void extra_reset(win_extra_field_t *e) {
    if (!e || !e->hwnd) return;
    WCHAR value[1024];
    const char *text = e->action == SNIP_FIELD_TRANSLATE_KEY ? "" : prefs_extra_text(e->action);
    if (win_wide(text, value, ARRAYSIZE(value))) SetWindowTextW(e->hwnd, value);
}

static void extra_apply_action(UINT action) {
    int slot = extra_slot(action);
    if (slot < 0) return;
    win_extra_field_t *e = &g_prefs.extras[slot];
    if (!e->hwnd) return;
    WCHAR value[1024];
    int n = GetWindowTextW(e->hwnd, value, ARRAYSIZE(value));
    if (n < 0) return;
    if (action == SNIP_FIELD_TRANSLATE_KEY) {
        char utf8[4096];
        int bytes = n ? WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, value, n, utf8, sizeof(utf8) - 1, NULL, NULL) : 0;
        if (n && bytes <= 0) {
            MessageBeep(MB_ICONWARNING);
            return;
        }
        utf8[bytes] = 0;
        if (!win_translate_save_key(utf8, (size_t)bytes)) {
            field_notice_hwnd(e->hwnd, WL_COULD_NOT_SAVE_THE_API_KEY, 1800);
            return;
        }
        SetWindowTextW(e->hwnd, L"");
        snip_core_set_translate_key_state(win_translate_has_key());
        InvalidateRect(GetParent(e->hwnd), NULL, FALSE);
        return;
    }
    WCHAR *start = value, *end = value + n;
    while (start < end && (*start == L' ' || *start == L'\t' || *start == L'\r' || *start == L'\n')) start++;
    while (end > start && (end[-1] == L' ' || end[-1] == L'\t' || end[-1] == L'\r' || end[-1] == L'\n')) end--;
    int count = (int)(end - start);
    char utf8[4096];
    int bytes = count ? WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, start, count, utf8, sizeof(utf8) - 1, NULL, NULL) : 0;
    if (count && bytes <= 0) {
        MessageBeep(MB_ICONWARNING);
        return;
    }
    utf8[bytes] = 0;
    if (!snip_core_set_translate_text(action, utf8)) {
        MessageBeep(MB_ICONWARNING);
        return;
    }
    extra_reset(e);
    win_apply_preferences();
    InvalidateRect(GetParent(e->hwnd), NULL, FALSE);
}

static LRESULT CALLBACK extra_edit_proc(HWND hwnd, UINT msg, WPARAM key, LPARAM data) {
    int slot = (int)GetWindowLongPtrW(hwnd, GWLP_USERDATA);
    if (slot < 0 || slot >= PREFS_EXTRA_SLOTS) return DefWindowProcW(hwnd, msg, key, data);
    win_extra_field_t *e = &g_prefs.extras[slot];
    if (msg == WM_SETFOCUS) {
        snip_core_prefs_blur();
        InvalidateRect(GetParent(hwnd), NULL, FALSE);
    } else if (msg == WM_CHAR) {
        if (key == 1) return SendMessageW(hwnd, EM_SETSEL, 0, -1);
        if (key == VK_RETURN) {
            extra_apply_action(e->action);
            return 0;
        }
        if (key == VK_ESCAPE) {
            extra_reset(e);
            SetFocus(GetParent(hwnd));
            return 0;
        }
    }
    return CallWindowProcW(e->edit_proc, hwnd, msg, key, data);
}

static void extra_layout(HWND parent, UINT dpi) {
    bool present[PREFS_EXTRA_SLOTS] = {0};
    snip_rect_t rects[PREFS_EXTRA_SLOTS] = {0};
    UINT count = snip_core_prefs_field_count();
    for (UINT i = 0; i < count; i++) {
        int slot = extra_slot(snip_core_prefs_field_action_at(i));
        if (slot < 0) continue;
        present[slot] = true;
        rects[slot] = snip_core_prefs_field_rect_at(i);
    }
    for (int slot = 0; slot < PREFS_EXTRA_SLOTS; slot++) {
        win_extra_field_t *e = &g_prefs.extras[slot];
        snip_rect_t r = rects[slot];
        if (!present[slot] || r.right <= r.left || r.bottom <= r.top) {
            if (e->hwnd) ShowWindow(e->hwnd, SW_HIDE);
            continue;
        }
        UINT action = extra_action(slot);
        if (!e->hwnd) {
            DWORD style = WS_CHILD | ES_AUTOHSCROLL | (action == SNIP_FIELD_TRANSLATE_KEY ? ES_PASSWORD : 0);
            e->hwnd = CreateWindowExW(0, L"EDIT", NULL, style, 0, 0, 0, 0, parent, NULL,
                                      GetModuleHandleW(NULL), NULL);
            if (!e->hwnd) continue;
            e->action = action;
            e->edit_proc = (WNDPROC)SetWindowLongPtrW(e->hwnd, GWLP_WNDPROC, (LONG_PTR)extra_edit_proc);
            SetWindowLongPtrW(e->hwnd, GWLP_USERDATA, (LONG_PTR)slot);
            SendMessageW(e->hwnd, EM_SETLIMITTEXT, 1023, 0);
            extra_reset(e);
        }
        if (!e->font || e->dpi != dpi) {
            WCHAR names[1024];
            int n = GetWindowTextW(e->hwnd, names, ARRAYSIZE(names));
            HFONT font = win_content_font(win_text_face(names, n), dpi);
            if (!font) continue;
            SendMessageW(e->hwnd, WM_SETFONT, (WPARAM)font, FALSE);
            if (e->font) DeleteObject(e->font);
            e->font = font;
            e->dpi = dpi;
        }
        int pad = MulDiv(8, dpi, 96), h = MulDiv(20, dpi, 96);
        SetWindowPos(e->hwnd, NULL, r.left + pad, (r.top + r.bottom - h) / 2,
                     r.right - r.left - 2 * pad, h, SWP_NOZORDER | SWP_NOACTIVATE | SWP_SHOWWINDOW);
    }
}

static void field_apply(void) {
    WCHAR value[1024], *path = value;
    char text[1024];
    UINT id = g_prefs.field_id;
    if (!g_prefs.field || id != snip_core_prefs_field()) return;
    int n = GetWindowTextW(g_prefs.field, value, ARRAYSIZE(value));
    if (id != SNIP_FIELD_APPS) {
        while (n && (path[n-1] == ' ' || path[n-1] == '\t')) path[--n] = 0;
        while (*path == ' ' || *path == '\t') ++path;
        if (*path == '"' && value + n > path + 1 && value[n-1] == '"') {
            value[n-1] = 0;
            ++path;
        }
        if (*path || id != SNIP_FIELD_SAVE) {
            bool full = *path && ((path[1] == ':' && path[2] == '\\') || (path[0] == '\\' && path[1] == '\\'));
            DWORD attr = full && lstrlenW(path) < MAX_PATH ? GetFileAttributesW(path) : INVALID_FILE_ATTRIBUTES;
            if (attr == INVALID_FILE_ATTRIBUTES || !(attr & FILE_ATTRIBUTE_DIRECTORY)) {
                field_notice(WL_ENTER_THE_FULL_PATH_OF_AN_EXISTING_FOLDER, 1800);
                SetFocus(g_prefs.field);
                // Replacing a longer path can leave the single-line control
                // scrolled beyond the drive letter, even when the new text fits.
                SendMessageW(g_prefs.field, EM_SETSEL, 0, 0);
                SendMessageW(g_prefs.field, EM_SCROLLCARET, 0, 0);
                SendMessageW(g_prefs.field, EM_SETSEL, 0, -1);
                return;
            }
        }
    }
    if (!WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, path, -1, text, sizeof(text), NULL, NULL) ||
        !(id == SNIP_FIELD_APPS ? snip_core_set_block_apps(text) : snip_core_set_output_dir(id == SNIP_FIELD_RECORD, text))) {
        field_notice(WL_SAVE_FAILED, 1800);
        SetFocus(g_prefs.field);
        return;
    }
    field_reset();
    if (id == SNIP_FIELD_APPS) win_apply_preferences();
    SetFocus(GetParent(g_prefs.field));
    field_notice(WL_SAVED, 1200);
}

static LRESULT CALLBACK field_edit_proc(HWND hwnd, UINT msg, WPARAM key, LPARAM data) {
    if (msg == WM_SETFOCUS) {
        snip_core_prefs_blur();
        InvalidateRect(GetParent(hwnd), NULL, FALSE);
    } else if (msg == WM_CHAR) {
        if (key == 1) return SendMessageW(hwnd, EM_SETSEL, 0, -1);
        if (key == VK_RETURN) {
            field_apply();
            return 0;
        }
        if (key == VK_ESCAPE) {
            field_reset();
            SetFocus(GetParent(hwnd));
            return 0;
        }
    }
    return CallWindowProcW(g_prefs.edit_proc, hwnd, msg, key, data);
}

static void field_layout(HWND parent, UINT dpi) {
    snip_rect_t r = snip_core_prefs_field_rect();
    UINT id = snip_core_prefs_field();
    if (r.right <= r.left) {
        if (g_prefs.field && id && g_prefs.field_id == id) {
            ShowWindow(g_prefs.field, SW_HIDE);
        } else if (g_prefs.field) {
            DestroyWindow(g_prefs.field);
            DeleteObject(g_prefs.field_font);
            g_prefs.field = NULL;
            g_prefs.field_font = NULL;
        }
        return;
    }
    if (!g_prefs.field) {
        g_prefs.field = CreateWindowExW(0, L"EDIT", NULL, WS_CHILD | ES_AUTOHSCROLL, 0, 0, 0, 0,
                                       parent, NULL, GetModuleHandleW(NULL), NULL);
        if (!g_prefs.field) return;
        g_prefs.edit_proc = (WNDPROC)SetWindowLongPtrW(g_prefs.field, GWLP_WNDPROC, (LONG_PTR)field_edit_proc);
        SendMessageW(g_prefs.field, EM_SETLIMITTEXT, 1023, 0);
        g_prefs.field_id = 0;
    }
    if (g_prefs.field_id != id) {
        g_prefs.field_id = id;
        field_reset();
    }
    if (!g_prefs.field_font || g_prefs.field_dpi != dpi) {
        WCHAR names[1024];
        int count = GetWindowTextW(g_prefs.field, names, ARRAYSIZE(names));
        HFONT font = win_content_font(win_text_face(names, count), dpi);
        if (!font) return;
        SendMessageW(g_prefs.field, WM_SETFONT, (WPARAM)font, FALSE);
        DeleteObject(g_prefs.field_font);
        g_prefs.field_font = font;
        g_prefs.field_dpi = dpi;
    }
    int pad = MulDiv(8, dpi, 96), h = MulDiv(20, dpi, 96);
    SetWindowPos(g_prefs.field, NULL, r.left + pad, (r.top + r.bottom - h) / 2, r.right - r.left - 2 * pad, h,
                 SWP_NOZORDER | SWP_NOACTIVATE | SWP_SHOWWINDOW);
}

/* Execute OS host actions triggered by Preferences canvas action buttons. */
static void win_prefs_handle_action(uint32_t act) {
    switch (act) {
        case 1:
            ShellExecuteW(NULL, L"open", L"https://github.com/MrTangLuyao/sniplite", NULL, NULL, SW_SHOWNORMAL);
            break;
        case 2: {
            wchar_t dir[MAX_PATH];
            lstrcpynW(dir, win_config_name(), MAX_PATH);
            wchar_t *slash = wcsrchr(dir, L'\\');
            if (slash) {
                slash[1] = 0;
                ShellExecuteW(NULL, L"open", dir, NULL, NULL, SW_SHOWNORMAL);
            }
            break;
        }
        case 3:
            if (*win_config_name()) ShellExecuteW(NULL, L"open", win_config_name(), NULL, NULL, SW_SHOWNORMAL);
            break;
        case 9:
        case 10:
        case 11:
            choose_directory(act);
            break;
        case 8:
        case 12:
            win_update_start(g_prefs.win, act == 12 ? WIN_UPDATE_INSTALL : WIN_UPDATE_CHECK);
            break;
        case 16:
            field_apply();
            break;
        case 17:
            field_reset();
            for (int slot = 0; slot < PREFS_EXTRA_SLOTS; slot++) extra_reset(&g_prefs.extras[slot]);
            break;
        case 18:
            win_translate_test(g_prefs.win);
            break;
        case SNIP_FIELD_TRANSLATE_URL:
        case SNIP_FIELD_TRANSLATE_MODEL:
        case SNIP_FIELD_TRANSLATE_KEY:
        case SNIP_FIELD_TRANSLATE_CUSTOM:
        case SNIP_FIELD_TRANSLATE_DEEPL_URL:
            extra_apply_action(act);
            break;
        case 14:
        case 15:
            win_ocr_manage(g_prefs.win, act == 14);
            break;
        case 13:
            ShellExecuteW(NULL, L"open", L"https://github.com/MrTangLuyao/sniplite/releases/latest", NULL, NULL, SW_SHOWNORMAL);
            break;
        default:
            break;
    }
}

/* Set the caption before the first show. Older DWM versions otherwise use
 * the previous theme until the window next changes activation. */
static void prefs_caption(HWND hwnd) {
    static int previous = -1;
    BOOL dark = snip_core_is_dark_theme();
    if (previous == dark) return;
    previous = dark;
    DwmSetWindowAttribute(hwnd, 20, &dark, sizeof(dark));
    if (IsWindowVisible(hwnd)) {
        /* Repaint only the frame. Keep focus and stacking order untouched. */
        BOOL active = GetActiveWindow() == hwnd;
        DefWindowProcW(hwnd, WM_NCACTIVATE, !active, 0);
        DefWindowProcW(hwnd, WM_NCACTIVATE, active, 0);
    }
}

/* Ensure the top-down BGRA DIB matches client size and render one Preferences frame. */
static void win_prefs_render(HWND hwnd, HDC target_dc, bool pulse) {
    RECT rc;
    GetClientRect(hwnd, &rc);
    int32_t w = rc.right - rc.left;
    int32_t h = rc.bottom - rc.top;
    if (w <= 0 || h <= 0) return;

    if (w != g_prefs.w || h != g_prefs.h || g_prefs.dib == NULL) {
        pulse = false;
        if (g_prefs.surface) DeleteDC(g_prefs.surface);
        g_prefs.surface = CreateCompatibleDC(target_dc);
        if (g_prefs.dib != NULL) DeleteObject(g_prefs.dib);
        g_prefs.dib = win_bitmap(w, h, &g_prefs.pixels);
        if (g_prefs.dib && g_prefs.surface) SelectObject(g_prefs.surface, g_prefs.dib);
        g_prefs.w = w;
        g_prefs.h = h;
    }
    if (!g_prefs.surface || !g_prefs.dib || !g_prefs.pixels) return;

    if (!pulse) prefs_caption(hwnd);

    if (snip_core_prefs_active_page() == 10) {
        UINT provider = snip_core_translate_provider();
        if (!g_prefs.translate_key_checked || g_prefs.translate_key_provider != provider) {
            bool changed = g_prefs.translate_key_checked && g_prefs.translate_key_provider != provider;
            g_prefs.translate_key_checked = true;
            g_prefs.translate_key_provider = provider;
            if (changed) {
                int slot = extra_slot(SNIP_FIELD_TRANSLATE_KEY);
                if (slot >= 0 && g_prefs.extras[slot].hwnd)
                    SetWindowTextW(g_prefs.extras[slot].hwnd, L"");
            }
            snip_core_set_translate_key_state(win_translate_has_key());
        }
    }

    // A clamped work area can leave less than two columns of content.
    // Keep the native edit control and the canvas on the same pixel grid.
    UINT dpi = GetDpiForWindow(hwnd);
    UINT fit = (UINT)max(96, w * 96 / 672);
    if (!dpi) dpi = 96;
    if (dpi > fit) dpi = fit;
    float scale = (float)dpi / 96.0f;
    snip_rect_t dirty = { 0, 0, w, h };
    bool animating = snip_core_prefs_render(g_prefs.pixels, w, h, scale, win_prefs_now_ms(), pulse ? &dirty : NULL);

    if (!pulse) {
        field_layout(hwnd, dpi);
        extra_layout(hwnd, dpi);
    }
    BitBlt(target_dc, dirty.left, dirty.top, dirty.right - dirty.left, dirty.bottom - dirty.top,
           g_prefs.surface, dirty.left, dirty.top, SRCCOPY);

    /* A 16ms interval can span two 15.6ms Windows timer ticks. The QPC
     * timestamp determines progress. Never change the system timer period. */
    if (animating) {
        if (!g_prefs.timer_running) {
            g_prefs.timer_running = SetTimer(hwnd, PREFS_RIPPLE_TIMER_ID, USER_TIMER_MINIMUM, NULL) != 0;
        }
    } else if (g_prefs.timer_running) {
        KillTimer(hwnd, PREFS_RIPPLE_TIMER_ID);
        g_prefs.timer_running = false;
    }
}

static const wchar_t *prefs_title(void) {
    static win_label_t text;
    return win_label(text, WL_SNIPLITE_PREFERENCES);
}

/* Hit-test the current page, including the open popup and scroll offset. */
static void prefs_cursor(int x, int y) {
    LPCWSTR id = IDC_ARROW;
    switch (snip_core_prefs_cursor(x, y)) {
        case SNIP_CURSOR_HAND: id = IDC_HAND; break;
        case SNIP_CURSOR_TEXT: id = IDC_IBEAM; break;
        case SNIP_CURSOR_HELP: id = IDC_HELP; break;
        default: break;
    }
    SetCursor(LoadCursorW(NULL, id));
}

/* Use the monitor work area, not the desktop bounds. The default
 * cascaded origin can put the last controls behind the taskbar. */
static void fit_preferences(HWND hwnd, const RECT *suggested, UINT dpi) {
    RECT current;
    if (!suggested && !GetWindowRect(hwnd, &current)) return;
    const RECT *at = suggested ? suggested : &current;
    MONITORINFO info = {.cbSize = sizeof(info)};
    if (!GetMonitorInfoW(MonitorFromRect(at, MONITOR_DEFAULTTONEAREST), &info)) return;
    RECT work = info.rcWork;
    RECT r = {0, 0, MulDiv(714, dpi, 96), MulDiv(575, dpi, 96)};
    AdjustWindowRectExForDpi(&r, WS_CAPTION | WS_SYSMENU, FALSE, 0, dpi);
    int w = min(r.right - r.left, work.right - work.left);
    int h = min(r.bottom - r.top, work.bottom - work.top);
    int x = max(work.left, min(at->left, work.right - w));
    int y = max(work.top, min(at->top, work.bottom - h));
    SetWindowPos(hwnd, NULL, x, y, w, h, SWP_NOZORDER | SWP_NOACTIVATE);
}

/* Keep the same key owner across native child edits and the folder dialog. */
static void prefs_activation(bool active) {
    if (active == g_prefs.active) return;
    g_prefs.active = active;
    win_bar_refresh_shortcuts();
    /* A topmost preview can cover the close button. Share its level only
     * while Preferences is active, leaving live recording controls alone. */
    bool raise = active && (win_long_active() || win_record_state() < 0);
    if (raise != g_prefs.raised &&
        SetWindowPos(g_prefs.win->prefs_hwnd, raise ? HWND_TOPMOST : HWND_NOTOPMOST,
                     0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE))
        g_prefs.raised = raise;
}

/* Window procedure routing input & ripple animation frames to shared Zig PrefsUi. */
static LRESULT CALLBACK prefs_wnd_proc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam) {
    switch (msg) {
        case WM_ACTIVATE:
            prefs_activation(LOWORD(wparam) != WA_INACTIVE || !IsWindowEnabled(hwnd));
            break;
        case WM_ENABLE:
            if (wparam) prefs_activation(GetActiveWindow() == hwnd);
            break;
        case WM_SHOWWINDOW:
            if (!wparam) prefs_activation(false);
            break;
        case WM_CTLCOLOREDIT: {
            bool dark = snip_core_is_dark_theme();
            HDC dc = (HDC)wparam;
            COLORREF field = dark ? RGB(47, 48, 48) : RGB(241, 241, 241);
            SetTextColor(dc, dark ? RGB(238, 239, 238) : RGB(32, 34, 33));
            SetBkColor(dc, field);
            SetDCBrushColor(dc, field);
            return (LRESULT)GetStockObject(DC_BRUSH);
        }
        case WM_SETCURSOR: {
            POINT pt;
            if (LOWORD(lparam) != HTCLIENT || !GetCursorPos(&pt) || !ScreenToClient(hwnd, &pt)) break;
            prefs_cursor(pt.x, pt.y);
            return TRUE;
        }
        case WM_ERASEBKGND:
            return 1;
        case WM_PAINT: {
            PAINTSTRUCT ps;
            HDC dc = BeginPaint(hwnd, &ps);
            win_prefs_render(hwnd, dc, false);
            EndPaint(hwnd, &ps);
            return 0;
        }
        case WM_TIMER:
            if (wparam == PREFS_RIPPLE_TIMER_ID) {
                if (!g_prefs.timer_running || GetUpdateRect(hwnd, NULL, FALSE)) return 0;
                HDC dc = GetDC(hwnd);
                if (dc) {
                    win_prefs_render(hwnd, dc, true);
                    ReleaseDC(hwnd, dc);
                }
                return 0;
            }
            break;
        case WM_DPICHANGED:
            fit_preferences(hwnd, (const RECT *)lparam, HIWORD(wparam));
            return 0;
        case WM_SETTINGCHANGE:
            if (wparam == SPI_SETWORKAREA) fit_preferences(hwnd, NULL, GetDpiForWindow(hwnd));
            win_refresh_appearance();
            SetWindowTextW(hwnd, prefs_title());
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        case WM_SIZE:
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        case WM_MOUSEMOVE: {
            int32_t x = (int32_t)(short)LOWORD(lparam);
            int32_t y = (int32_t)(short)HIWORD(lparam);
            TRACKMOUSEEVENT track = { sizeof(track), TME_LEAVE, hwnd, 0 };
            TrackMouseEvent(&track);
            if (GetCapture() == hwnd) prefs_cursor(x, y);
            if (snip_core_prefs_hover(x, y)) InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        }
        case WM_LBUTTONDOWN: {
            int32_t x = (int32_t)(short)LOWORD(lparam);
            int32_t y = (int32_t)(short)HIWORD(lparam);
            HWND focus = GetFocus();
            if (focus == g_prefs.field) SetFocus(hwnd);
            else {
                for (int slot = 0; slot < PREFS_EXTRA_SLOTS; slot++) {
                    if (focus && focus == g_prefs.extras[slot].hwnd) {
                        SetFocus(hwnd);
                        break;
                    }
                }
            }
            uint32_t prev_language = snip_core_language();
            uint32_t act = snip_core_prefs_mouse(SNIP_POINTER_DOWN, x, y, 0.0f, win_prefs_now_ms());
            if (prev_language != snip_core_language()) {
                SetWindowTextW(hwnd, prefs_title());
            }
            if (!act) SetCapture(hwnd);
            win_apply_preferences();
            InvalidateRect(hwnd, NULL, FALSE);
            if (act) {
                win_prefs_handle_action(act);
                if (act == 11) SetWindowTextW(hwnd, prefs_title());
                InvalidateRect(hwnd, NULL, FALSE);
            }
            return 0;
        }
        case WM_LBUTTONUP: {
            int32_t x = (int32_t)(short)LOWORD(lparam);
            int32_t y = (int32_t)(short)HIWORD(lparam);
            snip_core_prefs_mouse(SNIP_POINTER_UP, x, y, 0.0f, win_prefs_now_ms());
            if (GetCapture() == hwnd) ReleaseCapture();
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        }
        case WM_MOUSEWHEEL: {
            float delta = (float)GET_WHEEL_DELTA_WPARAM(wparam) / 120.0f;
            snip_core_prefs_mouse(SNIP_POINTER_WHEEL, 0, 0, delta, win_prefs_now_ms());
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        }
        case WM_MOUSELEAVE:
            if (GetCapture() != hwnd && snip_core_prefs_hover(-1, -1)) InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        case WM_CAPTURECHANGED:
            snip_core_prefs_mouse(SNIP_POINTER_UP, 0, 0, 0, win_prefs_now_ms());
            return 0;
        case WM_KILLFOCUS:
            snip_core_prefs_blur();
            win_apply_preferences();
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        case WM_SYSKEYDOWN:
        case WM_KEYDOWN: {
            if (snip_core_prefs_key((uint32_t)wparam, win_modifiers())) {
                win_apply_preferences();
                InvalidateRect(hwnd, NULL, FALSE);
                return 0;
            }
            break;
        }
        case WM_CLOSE:
            if (g_prefs.timer_running) {
                KillTimer(hwnd, PREFS_RIPPLE_TIMER_ID);
                g_prefs.timer_running = false;
            }
            snip_core_prefs_blur();
            win_apply_preferences();
            ShowWindow(hwnd, SW_HIDE);
            field_reset();
            for (int slot = 0; slot < PREFS_EXTRA_SLOTS; slot++) {
                if (g_prefs.extras[slot].hwnd) {
                    ShowWindow(g_prefs.extras[slot].hwnd, SW_HIDE);
                    extra_reset(&g_prefs.extras[slot]);
                }
            }
            if (g_prefs.surface) DeleteDC(g_prefs.surface);
            g_prefs.surface = NULL;
            if (g_prefs.dib) DeleteObject(g_prefs.dib);
            g_prefs.dib = NULL;
            g_prefs.pixels = NULL;
            win_text_reset();
            return 0;
        default:
            break;
    }
    return DefWindowProcW(hwnd, msg, wparam, lparam);
}

/* Open or focus the unified custom-drawn Win32 Preferences window. */
void win_settings_show(void *ctx) {
    assert(ctx != NULL);
    win_context_t *win = (win_context_t *)ctx;
    g_prefs.win = win;
    win_ocr_refresh(win);
    win_refresh_appearance();

    if (win->prefs_hwnd != NULL) {
        prefs_caption(win->prefs_hwnd);
        ShowWindow(win->prefs_hwnd, IsIconic(win->prefs_hwnd) ? SW_RESTORE : SW_SHOW);
        RedrawWindow(win->prefs_hwnd, NULL, NULL, RDW_INVALIDATE | RDW_UPDATENOW);
        SetForegroundWindow(win->prefs_hwnd);
        return;
    }

    static bool registered = false;
    const wchar_t *cls = L"sniplite_next.prefs";
    if (!registered) {
        WNDCLASSEXW wc;
        memset(&wc, 0, sizeof(wc));
        wc.cbSize = sizeof(wc);
        wc.lpfnWndProc = prefs_wnd_proc;
        wc.hInstance = win->instance;
        wc.hIcon = LoadIconW(win->instance, MAKEINTRESOURCEW(1));
        wc.hCursor = LoadCursorW(NULL, IDC_ARROW);
        wc.lpszClassName = cls;
        RegisterClassExW(&wc);
        registered = true;
    }

    HWND hwnd = CreateWindowExW(0, cls, prefs_title(), WS_CAPTION | WS_SYSMENU | WS_CLIPCHILDREN,
        CW_USEDEFAULT, CW_USEDEFAULT, CW_USEDEFAULT, CW_USEDEFAULT, NULL, NULL, win->instance, NULL);
    if (hwnd == NULL) return;

    win->prefs_hwnd = hwnd;
    prefs_caption(hwnd);
    fit_preferences(hwnd, NULL, GetDpiForWindow(hwnd));
    /* A hidden startup shortcut can override the first ShowWindow call. */
    SetWindowPos(hwnd, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
    RedrawWindow(hwnd, NULL, NULL, RDW_INVALIDATE | RDW_UPDATENOW);
}
