#include "win_tray_ui.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32

#include <windows.h>
#include <shellapi.h>
#include <commctrl.h>
#include <dwmapi.h>

#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif
#ifndef DWMWCP_ROUND
#define DWMWCP_ROUND 2
#endif
#ifndef NINF_KEY
#define NINF_KEY 0x1
#endif
#ifndef NIN_SELECT
#define NIN_SELECT (WM_USER + 0)
#endif
#ifndef NIN_KEYSELECT
#define NIN_KEYSELECT (NIN_SELECT | NINF_KEY)
#endif
#ifndef ODS_NOFOCUSRECT
#define ODS_NOFOCUSRECT 0x0200
#endif

#define IDI_PARAAIR 101

#define WM_APP_TRAY    (WM_APP + 1)
#define WM_APP_REFRESH (WM_APP + 2)
#define WM_APP_QUIT    (WM_APP + 3)

#define IDC_PRIMARY_BTN    1001
#define IDC_SECONDARY_BTN  1002
#define IDC_ACCOUNT_BTN    1003
#define IDC_REFRESH_BTN    1004
#define IDC_DRIVE_COMBO    1005
#define IDC_LETTER_COMBO   1006
#define IDC_AUTOSTART_CHK  1007
#define IDC_SIGNOUT_BTN    1008
#define IDC_QUIT_BTN       1009
#define IDC_DRIVE_LBL      1010
#define IDC_LETTER_LBL     1011
#define IDC_STATUS_LBL     1012

#define IDM_TRAY_OPEN      2001
#define IDM_TRAY_CONNECT   2002
#define IDM_TRAY_SIGNIN    2003
#define IDM_TRAY_WINFSP    2004
#define IDM_TRAY_SHOW      2005
#define IDM_TRAY_ACCOUNT   2006
#define IDM_TRAY_AUTOSTART 2007
#define IDM_TRAY_ABOUT     2008
#define IDM_TRAY_QUIT      2009

static const wchar_t *kWindowClass = L"ParaAirTrayPanelWindow";
static const wchar_t *kSingleInstanceMutex = L"Local\\ParaAir.WindowsTrayApp";
static const wchar_t *kShowWindowMessage = L"ParaAir.WindowsTrayApp.Show";
static const wchar_t *kQuitWindowMessage = L"ParaAir.WindowsTrayApp.Quit";
static const wchar_t *kRunKeyPath = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
static const wchar_t *kRunValueName = L"ParaAir";
static const wchar_t *kDriveLetters[6] = { L"Auto", L"P:", L"Q:", L"R:", L"S:", L"Z:" };

/* ParaAir light-panel palette (matches site/app-panel-light.png) */
static const COLORREF kPaperBg      = RGB(245, 243, 238);
static const COLORREF kCardBg       = RGB(255, 255, 255);
static const COLORREF kInk          = RGB(20, 21, 24);
static const COLORREF kMuted        = RGB(91, 95, 103);
static const COLORREF kBorder       = RGB(221, 220, 214);
static const COLORREF kSage         = RGB(52, 101, 82);
static const COLORREF kSageLight    = RGB(142, 184, 164);
static const COLORREF kWarning      = RGB(184, 107, 43);
static const COLORREF kFocus        = RGB(10, 102, 232);

struct paraair_tray_ui {
    HWND hwnd;
    HINSTANCE hinst;
    HICON icon_small;
    HICON icon_large;
    HFONT font_title;
    HFONT font_body;
    HFONT font_bold;
    HFONT font_small;
    HBRUSH brush_bg;
    NOTIFYICONDATAW nid;
    CRITICAL_SECTION lock;
    paraair_tray_state_t state;
    paraair_tray_action_fn on_action;
    void *user_ctx;
    HWND lbl_status;
    HWND btn_primary;
    char prev_status_text[192];
    HWND btn_secondary;
    HWND btn_account;
    HWND btn_refresh;
    HWND lbl_drive;
    HWND combo_drive;
    HWND lbl_letter;
    HWND combo_letter;
    HWND chk_autostart;
    HWND btn_signout;
    HWND btn_quit;
    UINT msg_taskbar_created;
    UINT msg_show_window;
    UINT msg_quit_window;
    int dpi;
    int suppress_combo_events;
    int quit_requested;
};

static int scale_px(const struct paraair_tray_ui *ui, int px) {
    return MulDiv(px, ui->dpi > 0 ? ui->dpi : 96, 96);
}

static void utf8_to_wide_buf(const char *src, wchar_t *dst, int dst_chars) {
    if (!dst || dst_chars <= 0) return;
    dst[0] = L'\0';
    if (!src || !src[0]) return;
    MultiByteToWideChar(CP_UTF8, 0, src, -1, dst, dst_chars);
    dst[dst_chars - 1] = L'\0';
}

static HFONT make_font(const struct paraair_tray_ui *ui, int pt, int weight) {
    int height = -MulDiv(pt, ui->dpi > 0 ? ui->dpi : 96, 72);
    return CreateFontW(height, 0, 0, 0, weight, FALSE, FALSE, FALSE,
                       DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                       CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_SWISS, L"Segoe UI");
}

static void recreate_fonts(struct paraair_tray_ui *ui) {
    if (ui->font_title) DeleteObject(ui->font_title);
    if (ui->font_body)  DeleteObject(ui->font_body);
    if (ui->font_bold)  DeleteObject(ui->font_bold);
    if (ui->font_small) DeleteObject(ui->font_small);
    ui->font_title = make_font(ui, 14, FW_SEMIBOLD);
    ui->font_body  = make_font(ui, 10, FW_NORMAL);
    ui->font_bold  = make_font(ui, 10, FW_SEMIBOLD);
    ui->font_small = make_font(ui, 9,  FW_NORMAL);
}

static void layout_controls(struct paraair_tray_ui *ui, int cw) {
    int pad = scale_px(ui, 22);
    int innerW = cw - pad * 2;
    if (innerW < 100) innerW = scale_px(ui, 336);
    int letterW = scale_px(ui, 76);
    int gap = scale_px(ui, 8);
    int driveW = innerW - letterW - gap;
    int secY = scale_px(ui, 206);
    int btnH = scale_px(ui, 34);
    int colW = (innerW - gap * 2) / 3;
    int footY = scale_px(ui, 304);

    if (ui->lbl_status) {
        int textLeft = pad + scale_px(ui, 34) + scale_px(ui, 14);
        int statusLeft = textLeft + scale_px(ui, 10) + scale_px(ui, 7);
        SendMessageW(ui->lbl_status, WM_SETFONT, (WPARAM)ui->font_body, TRUE);
        SetWindowPos(ui->lbl_status, NULL, statusLeft, scale_px(ui, 46), cw - pad - statusLeft, scale_px(ui, 20), SWP_NOZORDER | SWP_NOACTIVATE);
    }
    if (ui->btn_primary) {
        SetWindowPos(ui->btn_primary, NULL, pad, scale_px(ui, 80), innerW, scale_px(ui, 40), SWP_NOZORDER | SWP_NOACTIVATE);
    }
    if (ui->lbl_drive) {
        SendMessageW(ui->lbl_drive, WM_SETFONT, (WPARAM)ui->font_small, TRUE);
        SetWindowPos(ui->lbl_drive, NULL, pad, scale_px(ui, 146), driveW, scale_px(ui, 18), SWP_NOZORDER | SWP_NOACTIVATE);
    }
    if (ui->combo_drive) {
        SendMessageW(ui->combo_drive, WM_SETFONT, (WPARAM)ui->font_body, TRUE);
        SetWindowPos(ui->combo_drive, NULL, pad, scale_px(ui, 166), driveW, scale_px(ui, 180), SWP_NOZORDER | SWP_NOACTIVATE);
    }
    if (ui->lbl_letter) {
        SendMessageW(ui->lbl_letter, WM_SETFONT, (WPARAM)ui->font_small, TRUE);
        SetWindowPos(ui->lbl_letter, NULL, pad + driveW + gap, scale_px(ui, 146), letterW, scale_px(ui, 18), SWP_NOZORDER | SWP_NOACTIVATE);
    }
    if (ui->combo_letter) {
        SendMessageW(ui->combo_letter, WM_SETFONT, (WPARAM)ui->font_body, TRUE);
        SetWindowPos(ui->combo_letter, NULL, pad + driveW + gap, scale_px(ui, 166), letterW, scale_px(ui, 180), SWP_NOZORDER | SWP_NOACTIVATE);
    }
    if (ui->btn_secondary) {
        SetWindowPos(ui->btn_secondary, NULL, pad, secY, colW, btnH, SWP_NOZORDER | SWP_NOACTIVATE);
    }
    if (ui->btn_account) {
        SetWindowPos(ui->btn_account, NULL, pad + colW + gap, secY, colW, btnH, SWP_NOZORDER | SWP_NOACTIVATE);
    }
    if (ui->btn_refresh) {
        SetWindowPos(ui->btn_refresh, NULL, pad + (colW + gap) * 2, secY, innerW - (colW + gap) * 2, btnH, SWP_NOZORDER | SWP_NOACTIVATE);
    }
    if (ui->chk_autostart) {
        SendMessageW(ui->chk_autostart, WM_SETFONT, (WPARAM)ui->font_body, TRUE);
        SetWindowPos(ui->chk_autostart, NULL, pad, scale_px(ui, 254), innerW, scale_px(ui, 26), SWP_NOZORDER | SWP_NOACTIVATE);
    }
    if (ui->btn_signout) {
        SetWindowPos(ui->btn_signout, NULL, cw - pad - scale_px(ui, 148), footY, scale_px(ui, 62), scale_px(ui, 26), SWP_NOZORDER | SWP_NOACTIVATE);
    }
    if (ui->btn_quit) {
        SetWindowPos(ui->btn_quit, NULL, cw - pad - scale_px(ui, 82), footY, scale_px(ui, 82), scale_px(ui, 26), SWP_NOZORDER | SWP_NOACTIVATE);
    }
}

static void register_tray_icon(struct paraair_tray_ui *ui) {
    paraair_tray_state_t st;
    EnterCriticalSection(&ui->lock);
    st = ui->state;
    LeaveCriticalSection(&ui->lock);

    memset(&ui->nid, 0, sizeof(ui->nid));
    ui->nid.cbSize = sizeof(ui->nid);
    ui->nid.hWnd = ui->hwnd;
    ui->nid.uID = 1;
    ui->nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP;
    ui->nid.uCallbackMessage = WM_APP_TRAY;
    ui->nid.hIcon = ui->icon_small;
    utf8_to_wide_buf(st.tray_tooltip[0] ? st.tray_tooltip : "ParaAir", ui->nid.szTip, 128);
    Shell_NotifyIconW(NIM_ADD, &ui->nid);
    ui->nid.uVersion = NOTIFYICON_VERSION_4;
    Shell_NotifyIconW(NIM_SETVERSION, &ui->nid);
}

static void dispatch_action(struct paraair_tray_ui *ui, int32_t action, int32_t arg) {
    if (ui && ui->on_action) {
        ui->on_action(ui->user_ctx, action, arg);
    }
}

static void update_tray_tooltip(struct paraair_tray_ui *ui, const paraair_tray_state_t *st) {
    utf8_to_wide_buf(st->tray_tooltip[0] ? st->tray_tooltip : "ParaAir", ui->nid.szTip, 128);
    ui->nid.uFlags = NIF_TIP | NIF_SHOWTIP;
    Shell_NotifyIconW(NIM_MODIFY, &ui->nid);
}

static void sync_controls(struct paraair_tray_ui *ui) {
    paraair_tray_state_t st;
    EnterCriticalSection(&ui->lock);
    st = ui->state;
    LeaveCriticalSection(&ui->lock);

    wchar_t buf[256];
    if (ui->lbl_status && strncmp(ui->prev_status_text, st.status_text, sizeof(ui->prev_status_text)) != 0) {
        memcpy(ui->prev_status_text, st.status_text, sizeof(ui->prev_status_text));
        ui->prev_status_text[sizeof(ui->prev_status_text) - 1] = '\0';
        utf8_to_wide_buf(st.status_text, buf, 256);
        SetWindowTextW(ui->lbl_status, buf);
        NotifyWinEvent(EVENT_OBJECT_NAMECHANGE, ui->lbl_status, OBJID_CLIENT, CHILDID_SELF);
    }
    utf8_to_wide_buf(st.primary_label, buf, 256);
    SetWindowTextW(ui->btn_primary, buf);
    EnableWindow(ui->btn_primary, st.primary_enabled ? TRUE : FALSE);

    utf8_to_wide_buf(st.secondary_label, buf, 256);
    SetWindowTextW(ui->btn_secondary, buf);
    EnableWindow(ui->btn_secondary, st.secondary_enabled ? TRUE : FALSE);

    ShowWindow(ui->btn_signout, st.is_signed_in ? SW_SHOW : SW_HIDE);
    SendMessageW(ui->chk_autostart, BM_SETCHECK, st.autostart_enabled ? BST_CHECKED : BST_UNCHECKED, 0);

    int pickers_enabled = (!st.is_mounted && st.tone != PARAAIR_TONE_BUSY && st.drive_count > 0) ? 1 : 0;
    ui->suppress_combo_events = 1;
    SendMessageW(ui->combo_drive, CB_RESETCONTENT, 0, 0);
    if (st.drive_count > 0) {
        int count = st.drive_count < PARAAIR_TRAY_MAX_DRIVES ? st.drive_count : PARAAIR_TRAY_MAX_DRIVES;
        for (int i = 0; i < count; i++) {
            utf8_to_wide_buf(st.drive_names[i], buf, 256);
            SendMessageW(ui->combo_drive, CB_ADDSTRING, 0, (LPARAM)buf);
        }
        int sel = (st.selected_drive_index >= 0 && st.selected_drive_index < count) ? st.selected_drive_index : 0;
        SendMessageW(ui->combo_drive, CB_SETCURSEL, (WPARAM)sel, 0);
        EnableWindow(ui->combo_drive, pickers_enabled ? TRUE : FALSE);
    } else {
        SendMessageW(ui->combo_drive, CB_ADDSTRING, 0, (LPARAM)L"No drives configured");
        SendMessageW(ui->combo_drive, CB_SETCURSEL, 0, 0);
        EnableWindow(ui->combo_drive, FALSE);
    }
    int letterSel = (st.selected_letter_index >= 0 && st.selected_letter_index < 6) ? st.selected_letter_index : 0;
    SendMessageW(ui->combo_letter, CB_SETCURSEL, (WPARAM)letterSel, 0);
    EnableWindow(ui->combo_letter, pickers_enabled ? TRUE : FALSE);
    ui->suppress_combo_events = 0;

    update_tray_tooltip(ui, &st);
    InvalidateRect(ui->hwnd, NULL, TRUE);
}

static void position_panel_window(struct paraair_tray_ui *ui, int near_tray) {
    RECT work;
    SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0);
    RECT rc;
    GetWindowRect(ui->hwnd, &rc);
    int w = rc.right - rc.left;
    int h = rc.bottom - rc.top;
    int margin = scale_px(ui, 12);
    int x, y;
    if (near_tray) {
        x = work.right - w - margin;
        y = work.bottom - h - margin;
    } else {
        x = work.left + ((work.right - work.left) - w) / 2;
        y = work.top + ((work.bottom - work.top) - h) / 2;
    }
    ShowWindow(ui->hwnd, SW_SHOWNORMAL);
    SetWindowPos(ui->hwnd, HWND_TOPMOST, x, y, 0, 0, SWP_NOSIZE | SWP_SHOWWINDOW);
    SetWindowPos(ui->hwnd, HWND_NOTOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
    SetForegroundWindow(ui->hwnd);
}

static void show_tray_menu(struct paraair_tray_ui *ui) {
    paraair_tray_state_t st;
    EnterCriticalSection(&ui->lock);
    st = ui->state;
    LeaveCriticalSection(&ui->lock);

    HMENU menu = CreatePopupMenu();
    if (!menu) return;

    wchar_t header[256];
    char combined[256];
    snprintf(combined, sizeof(combined), "%s - %s",
             st.title[0] ? st.title : "ParaAir",
             st.status_text[0] ? st.status_text : "Ready");
    utf8_to_wide_buf(combined, header, 256);
    AppendMenuW(menu, MF_STRING | MF_DISABLED | MF_GRAYED, 0, header);
    AppendMenuW(menu, MF_SEPARATOR, 0, NULL);

    if (!st.winfsp_installed) {
        AppendMenuW(menu, MF_STRING, IDM_TRAY_WINFSP, L"Install WinFsp 2.2...");
    } else if (!st.is_signed_in) {
        AppendMenuW(menu, MF_STRING, IDM_TRAY_SIGNIN, L"Sign in to ParaAir Cloud...");
    } else {
        if (st.is_mounted) {
            AppendMenuW(menu, MF_STRING, IDM_TRAY_OPEN, L"Open in File Explorer");
            AppendMenuW(menu, MF_STRING, IDM_TRAY_CONNECT, L"Disconnect Drive");
        } else {
            UINT flags = MF_STRING | (st.secondary_enabled ? 0 : MF_GRAYED);
            wchar_t connectLabel[128];
            utf8_to_wide_buf(st.primary_label[0] ? st.primary_label : "Connect Drive", connectLabel, 128);
            AppendMenuW(menu, flags, IDM_TRAY_CONNECT, connectLabel);
        }
    }

    AppendMenuW(menu, MF_SEPARATOR, 0, NULL);
    AppendMenuW(menu, MF_STRING, IDM_TRAY_SHOW, L"Show ParaAir");
    AppendMenuW(menu, MF_STRING, IDM_TRAY_ACCOUNT, L"Account & Billing...");
    AppendMenuW(menu, MF_STRING | (st.autostart_enabled ? MF_CHECKED : 0),
                IDM_TRAY_AUTOSTART, L"Start at Windows sign-in");
    AppendMenuW(menu, MF_STRING, IDM_TRAY_ABOUT, L"About ParaAir && WinFsp");
    AppendMenuW(menu, MF_SEPARATOR, 0, NULL);
    AppendMenuW(menu, MF_STRING, IDM_TRAY_QUIT, L"Quit ParaAir");

    POINT pt;
    GetCursorPos(&pt);
    SetForegroundWindow(ui->hwnd);
    UINT cmd = (UINT)TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY,
                                    pt.x, pt.y, 0, ui->hwnd, NULL);
    DestroyMenu(menu);

    switch (cmd) {
    case IDM_TRAY_OPEN:      dispatch_action(ui, PARAAIR_ACTION_OPEN_EXPLORER, 0); break;
    case IDM_TRAY_CONNECT:   dispatch_action(ui, st.is_mounted ? PARAAIR_ACTION_TOGGLE_CONNECT : PARAAIR_ACTION_PRIMARY, 0); break;
    case IDM_TRAY_SIGNIN:    dispatch_action(ui, PARAAIR_ACTION_SIGN_IN, 0); break;
    case IDM_TRAY_WINFSP:    dispatch_action(ui, PARAAIR_ACTION_INSTALL_WINFSP, 0); break;
    case IDM_TRAY_SHOW:      position_panel_window(ui, 1); break;
    case IDM_TRAY_ACCOUNT:   dispatch_action(ui, PARAAIR_ACTION_OPEN_ACCOUNT, 0); break;
    case IDM_TRAY_AUTOSTART: dispatch_action(ui, PARAAIR_ACTION_TOGGLE_AUTOSTART, st.autostart_enabled ? 0 : 1); break;
    case IDM_TRAY_ABOUT:     dispatch_action(ui, PARAAIR_ACTION_ABOUT, 0); break;
    case IDM_TRAY_QUIT:      dispatch_action(ui, PARAAIR_ACTION_QUIT, 0); break;
    default: break;
    }
}

static void draw_plane_mark(HDC hdc, int ox, int oy, int size) {
    /* Exact ParaAir paper-plane polygons from site/icon.svg (scaled from 454x460 box). */
    POINT wing[4] = {
        { ox + (0   * size) / 454, oy + (150 * size) / 460 },
        { ox + (454 * size) / 454, oy + (0   * size) / 460 },
        { ox + (316 * size) / 454, oy + (298 * size) / 460 },
        { ox + (244 * size) / 454, oy + (208 * size) / 460 }
    };
    POINT fold[4] = {
        { ox + (244 * size) / 454, oy + (208 * size) / 460 },
        { ox + (316 * size) / 454, oy + (298 * size) / 460 },
        { ox + (156 * size) / 454, oy + (460 * size) / 460 },
        { ox + (168 * size) / 454, oy + (256 * size) / 460 }
    };
    HPEN nullPen = (HPEN)GetStockObject(NULL_PEN);
    HPEN oldPen = (HPEN)SelectObject(hdc, nullPen);

    HBRUSH wingBrush = CreateSolidBrush(kInk);
    HBRUSH oldBrush = (HBRUSH)SelectObject(hdc, wingBrush);
    Polygon(hdc, wing, 4);

    HBRUSH foldBrush = CreateSolidBrush(kSageLight);
    SelectObject(hdc, foldBrush);
    Polygon(hdc, fold, 4);

    SelectObject(hdc, oldBrush);
    SelectObject(hdc, oldPen);
    DeleteObject(wingBrush);
    DeleteObject(foldBrush);
}

static void draw_focus_outline(HDC hdc, const struct paraair_tray_ui *ui, RECT rc, int radius) {
    int strokeW = scale_px(ui, 2);
    if (strokeW < 1) strokeW = 1;
    HPEN focusPen = CreatePen(PS_SOLID, strokeW, kFocus);
    HGDIOBJ hollowBr = GetStockObject(HOLLOW_BRUSH);
    HGDIOBJ oldPen = SelectObject(hdc, focusPen);
    HGDIOBJ oldBr = SelectObject(hdc, hollowBr);
    RoundRect(hdc, rc.left + 1, rc.top + 1, rc.right - 1, rc.bottom - 1, radius, radius);
    SelectObject(hdc, oldBr);
    SelectObject(hdc, oldPen);
    DeleteObject(focusPen);
}

static void draw_pill_button(struct paraair_tray_ui *ui, const DRAWITEMSTRUCT *dis) {
    HDC hdc = dis->hDC;
    RECT rc = dis->rcItem;
    int id = (int)dis->CtlID;
    int is_primary = (id == IDC_PRIMARY_BTN);
    int is_link = (id == IDC_SIGNOUT_BTN || id == IDC_QUIT_BTN);
    int disabled = (dis->itemState & ODS_DISABLED) != 0;
    int pressed = (dis->itemState & ODS_SELECTED) != 0;
    int focused = ((dis->itemState & ODS_FOCUS) != 0) && ((dis->itemState & ODS_NOFOCUSRECT) == 0);

    FillRect(hdc, &rc, ui->brush_bg);
    SetBkMode(hdc, TRANSPARENT);

    wchar_t text[128];
    GetWindowTextW(dis->hwndItem, text, 128);

    if (is_link) {
        SelectObject(hdc, ui->font_body);
        SetTextColor(hdc, disabled ? kBorder : (pressed ? kInk : kMuted));
        DrawTextW(hdc, text, -1, &rc, DT_SINGLELINE | DT_VCENTER | (id == IDC_QUIT_BTN ? DT_RIGHT : DT_LEFT));
        if (focused && !disabled) {
            draw_focus_outline(hdc, ui, rc, scale_px(ui, 8));
        }
        return;
    }

    int radius = rc.bottom - rc.top;
    COLORREF fill = is_primary ? (disabled ? RGB(150, 154, 160) : (pressed ? RGB(10, 11, 13) : kInk))
                               : (pressed ? RGB(238, 240, 237) : kCardBg);
    COLORREF stroke = is_primary ? fill : kBorder;
    HBRUSH br = CreateSolidBrush(fill);
    HPEN pen = CreatePen(PS_SOLID, 1, stroke);
    HGDIOBJ oldBr = SelectObject(hdc, br);
    HGDIOBJ oldPen = SelectObject(hdc, pen);
    RoundRect(hdc, rc.left, rc.top, rc.right, rc.bottom, radius, radius);
    SelectObject(hdc, oldBr);
    SelectObject(hdc, oldPen);
    DeleteObject(br);
    DeleteObject(pen);

    SelectObject(hdc, is_primary ? ui->font_bold : ui->font_body);
    SetTextColor(hdc, is_primary ? RGB(255, 255, 255) : (disabled ? kMuted : kInk));
    DrawTextW(hdc, text, -1, &rc, DT_SINGLELINE | DT_CENTER | DT_VCENTER);
    if (focused && !disabled) {
        draw_focus_outline(hdc, ui, rc, radius);
    }
}

static void paint_panel(struct paraair_tray_ui *ui, HDC hdc) {
    RECT client;
    GetClientRect(ui->hwnd, &client);
    FillRect(hdc, &client, ui->brush_bg);

    paraair_tray_state_t st;
    EnterCriticalSection(&ui->lock);
    st = ui->state;
    LeaveCriticalSection(&ui->lock);

    int pad = scale_px(ui, 22);
    int markSize = scale_px(ui, 34);
    draw_plane_mark(hdc, pad, scale_px(ui, 20), markSize);

    SetBkMode(hdc, TRANSPARENT);
    int textLeft = pad + markSize + scale_px(ui, 14);

    /* Title */
    SelectObject(hdc, ui->font_title);
    SetTextColor(hdc, kInk);
    wchar_t wbuf[256];
    utf8_to_wide_buf(st.title[0] ? st.title : "ParaAir", wbuf, 256);
    RECT titleRc = { textLeft, scale_px(ui, 16), client.right - pad, scale_px(ui, 44) };
    DrawTextW(hdc, wbuf, -1, &titleRc, DT_SINGLELINE | DT_END_ELLIPSIS | DT_VCENTER);

    /* Status dot + status text */
    COLORREF dotColor = kMuted;
    if (st.tone == PARAAIR_TONE_CONNECTED) dotColor = kSage;
    else if (st.tone == PARAAIR_TONE_WARNING) dotColor = kWarning;
    else if (st.tone == PARAAIR_TONE_BUSY) dotColor = kInk;

    int dotSize = scale_px(ui, 10);
    int dotY = scale_px(ui, 50);
    HBRUSH dotBr = CreateSolidBrush(dotColor);
    HPEN nullPen = (HPEN)GetStockObject(NULL_PEN);
    HGDIOBJ oldBr = SelectObject(hdc, dotBr);
    HGDIOBJ oldPen = SelectObject(hdc, nullPen);
    Ellipse(hdc, textLeft, dotY, textLeft + dotSize, dotY + dotSize);
    SelectObject(hdc, oldBr);
    SelectObject(hdc, oldPen);
    DeleteObject(dotBr);

    /* Status text is exposed via native STATIC control ui->lbl_status for MSAA/UIA screen readers */

    /* Subtle horizontal dividers */
    HPEN sepPen = CreatePen(PS_SOLID, 1, kBorder);
    SelectObject(hdc, sepPen);
    int sep1 = scale_px(ui, 134);
    MoveToEx(hdc, pad, sep1, NULL);
    LineTo(hdc, client.right - pad, sep1);

    int sep2 = scale_px(ui, 294);
    MoveToEx(hdc, pad, sep2, NULL);
    LineTo(hdc, client.right - pad, sep2);
    SelectObject(hdc, oldPen);
    DeleteObject(sepPen);

    /* Account line at bottom-left (Drive & Letter labels are native STATIC controls for MSAA/UIA accessibility) */
    SelectObject(hdc, ui->font_small);
    SetTextColor(hdc, kMuted);
    utf8_to_wide_buf(st.account_text[0] ? st.account_text : "Apache-2.0 - WinFsp", wbuf, 256);
    RECT acctRc = { pad, scale_px(ui, 304), client.right - scale_px(ui, 165), scale_px(ui, 330) };
    DrawTextW(hdc, wbuf, -1, &acctRc, DT_SINGLELINE | DT_END_ELLIPSIS | DT_VCENTER);
}

static LRESULT CALLBACK panel_wndproc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    struct paraair_tray_ui *ui = (struct paraair_tray_ui *)GetWindowLongPtrW(hwnd, GWLP_USERDATA);
    switch (msg) {
    case WM_PAINT: {
        PAINTSTRUCT ps;
        HDC hdc = BeginPaint(hwnd, &ps);
        if (ui) paint_panel(ui, hdc);
        EndPaint(hwnd, &ps);
        return 0;
    }
    case WM_DPICHANGED: {
        if (ui) {
            ui->dpi = (int)HIWORD(wParam);
            if (ui->dpi <= 0) ui->dpi = 96;
            recreate_fonts(ui);
            const RECT *suggested = (const RECT *)lParam;
            if (suggested) {
                SetWindowPos(hwnd, NULL,
                             suggested->left, suggested->top,
                             suggested->right - suggested->left,
                             suggested->bottom - suggested->top,
                             SWP_NOZORDER | SWP_NOACTIVATE);
            }
            RECT client;
            GetClientRect(hwnd, &client);
            layout_controls(ui, client.right - client.left);
            InvalidateRect(hwnd, NULL, TRUE);
        }
        return 0;
    }
    case WM_CTLCOLORSTATIC:
    case WM_CTLCOLORBTN: {
        if (ui) {
            HDC hdc = (HDC)wParam;
            HWND ctl = (HWND)lParam;
            SetBkMode(hdc, TRANSPARENT);
            SetTextColor(hdc, (ctl == ui->lbl_drive || ctl == ui->lbl_letter || ctl == ui->lbl_status) ? kMuted : kInk);
            return (LRESULT)ui->brush_bg;
        }
        break;
    }
    case WM_DRAWITEM: {
        if (ui && lParam) {
            draw_pill_button(ui, (const DRAWITEMSTRUCT *)lParam);
            return TRUE;
        }
        break;
    }
    case WM_COMMAND: {
        if (!ui) break;
        int id = LOWORD(wParam);
        int code = HIWORD(wParam);
        if (code == BN_CLICKED) {
            switch (id) {
            case IDC_PRIMARY_BTN:   dispatch_action(ui, PARAAIR_ACTION_PRIMARY, 0); return 0;
            case IDC_SECONDARY_BTN: dispatch_action(ui, PARAAIR_ACTION_TOGGLE_CONNECT, 0); return 0;
            case IDC_ACCOUNT_BTN:   dispatch_action(ui, PARAAIR_ACTION_OPEN_ACCOUNT, 0); return 0;
            case IDC_REFRESH_BTN:   dispatch_action(ui, PARAAIR_ACTION_REFRESH, 0); return 0;
            case IDC_AUTOSTART_CHK: {
                LRESULT checked = SendMessageW(ui->chk_autostart, BM_GETCHECK, 0, 0);
                dispatch_action(ui, PARAAIR_ACTION_TOGGLE_AUTOSTART, checked == BST_CHECKED ? 1 : 0);
                return 0;
            }
            case IDC_SIGNOUT_BTN:   dispatch_action(ui, PARAAIR_ACTION_SIGN_OUT, 0); return 0;
            case IDC_QUIT_BTN:      dispatch_action(ui, PARAAIR_ACTION_QUIT, 0); return 0;
            default: break;
            }
        } else if (code == CBN_SELCHANGE && !ui->suppress_combo_events) {
            if (id == IDC_DRIVE_COMBO) {
                int sel = (int)SendMessageW(ui->combo_drive, CB_GETCURSEL, 0, 0);
                dispatch_action(ui, PARAAIR_ACTION_SELECT_DRIVE, sel);
                return 0;
            } else if (id == IDC_LETTER_COMBO) {
                int sel = (int)SendMessageW(ui->combo_letter, CB_GETCURSEL, 0, 0);
                dispatch_action(ui, PARAAIR_ACTION_SELECT_LETTER, sel);
                return 0;
            }
        }
        break;
    }
    case WM_APP_TRAY: {
        if (!ui) break;
        UINT ev = LOWORD(lParam);
        if (ev == WM_LBUTTONUP || ev == NIN_SELECT || ev == NIN_KEYSELECT || ev == WM_LBUTTONDBLCLK) {
            if (IsWindowVisible(hwnd)) {
                ShowWindow(hwnd, SW_HIDE);
            } else {
                position_panel_window(ui, 1);
            }
        } else if (ev == WM_RBUTTONUP || ev == WM_CONTEXTMENU) {
            show_tray_menu(ui);
        }
        return 0;
    }
    case WM_APP_REFRESH:
        if (ui) sync_controls(ui);
        return 0;
    case WM_APP_QUIT:
        if (ui) ui->quit_requested = 1;
        DestroyWindow(hwnd);
        return 0;
    case WM_CLOSE:
        if (ui && !ui->quit_requested) {
            ShowWindow(hwnd, SW_HIDE);
            return 0;
        }
        DestroyWindow(hwnd);
        return 0;
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    default:
        if (ui) {
            if (ui->msg_taskbar_created != 0 && msg == ui->msg_taskbar_created) {
                register_tray_icon(ui);
                return 0;
            }
            if (ui->msg_show_window != 0 && msg == ui->msg_show_window) {
                position_panel_window(ui, 0);
                return 0;
            }
            if (ui->msg_quit_window != 0 && msg == ui->msg_quit_window) {
                dispatch_action(ui, PARAAIR_ACTION_QUIT, 0);
                return 0;
            }
        }
        break;
    }
    return DefWindowProcW(hwnd, msg, wParam, lParam);
}

int32_t paraair_tray_run(const paraair_tray_state_t *initial_state,
                         paraair_tray_ready_fn on_ready,
                         paraair_tray_action_fn on_action,
                         void *user_ctx) {
    UINT showMsg = RegisterWindowMessageW(kShowWindowMessage);
    HANDLE mutex = CreateMutexW(NULL, TRUE, kSingleInstanceMutex);
    if (mutex && GetLastError() == ERROR_ALREADY_EXISTS) {
        HWND existing = FindWindowW(kWindowClass, NULL);
        if (existing) {
            if (showMsg != 0) PostMessageW(existing, showMsg, 0, 0);
            else ShowWindow(existing, SW_SHOWNORMAL);
            SetForegroundWindow(existing);
        }
        CloseHandle(mutex);
        return 2;
    }

    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    INITCOMMONCONTROLSEX icc = { sizeof(icc), ICC_STANDARD_CLASSES | ICC_WIN95_CLASSES };
    InitCommonControlsEx(&icc);

    struct paraair_tray_ui *ui = (struct paraair_tray_ui *)calloc(1, sizeof(*ui));
    if (!ui) {
        if (mutex) CloseHandle(mutex);
        return 1;
    }
    InitializeCriticalSection(&ui->lock);
    if (initial_state) ui->state = *initial_state;
    ui->on_action = on_action;
    ui->user_ctx = user_ctx;
    ui->hinst = GetModuleHandleW(NULL);
    ui->msg_taskbar_created = RegisterWindowMessageW(L"TaskbarCreated");
    ui->msg_show_window = showMsg;
    ui->msg_quit_window = RegisterWindowMessageW(kQuitWindowMessage);
    ui->dpi = (int)GetDpiForSystem();
    if (ui->dpi <= 0) ui->dpi = 96;

    ui->icon_large = (HICON)LoadImageW(ui->hinst, MAKEINTRESOURCEW(IDI_PARAAIR), IMAGE_ICON,
                                       GetSystemMetrics(SM_CXICON), GetSystemMetrics(SM_CYICON), LR_DEFAULTCOLOR);
    ui->icon_small = (HICON)LoadImageW(ui->hinst, MAKEINTRESOURCEW(IDI_PARAAIR), IMAGE_ICON,
                                       GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), LR_DEFAULTCOLOR);
    if (!ui->icon_small) ui->icon_small = LoadIconW(NULL, IDI_APPLICATION);
    if (!ui->icon_large) ui->icon_large = ui->icon_small;

    recreate_fonts(ui);
    ui->brush_bg = CreateSolidBrush(kPaperBg);

    WNDCLASSEXW wc;
    memset(&wc, 0, sizeof(wc));
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = panel_wndproc;
    wc.hInstance = ui->hinst;
    wc.hIcon = ui->icon_large;
    wc.hIconSm = ui->icon_small;
    wc.hCursor = LoadCursorW(NULL, IDC_ARROW);
    wc.hbrBackground = ui->brush_bg;
    wc.lpszClassName = kWindowClass;
    RegisterClassExW(&wc);

    int cw = scale_px(ui, 380);
    int ch = scale_px(ui, 344);
    RECT wr = { 0, 0, cw, ch };
    DWORD style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX;
    AdjustWindowRectExForDpi(&wr, style, FALSE, 0, (UINT)ui->dpi);

    ui->hwnd = CreateWindowExW(0, kWindowClass, L"ParaAir", style,
                               CW_USEDEFAULT, CW_USEDEFAULT,
                               wr.right - wr.left, wr.bottom - wr.top,
                               NULL, NULL, ui->hinst, NULL);
    if (!ui->hwnd) {
        if (mutex) CloseHandle(mutex);
        DeleteCriticalSection(&ui->lock);
        free(ui);
        return 1;
    }
    SetWindowLongPtrW(ui->hwnd, GWLP_USERDATA, (LONG_PTR)ui);

    int actualDpi = (int)GetDpiForWindow(ui->hwnd);
    if (actualDpi > 0 && actualDpi != ui->dpi) {
        ui->dpi = actualDpi;
        recreate_fonts(ui);
        cw = scale_px(ui, 380);
        ch = scale_px(ui, 344);
        RECT dwr = { 0, 0, cw, ch };
        AdjustWindowRectExForDpi(&dwr, style, FALSE, 0, (UINT)ui->dpi);
        SetWindowPos(ui->hwnd, NULL, 0, 0, dwr.right - dwr.left, dwr.bottom - dwr.top,
                     SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
    }

    DWORD cornerPref = DWMWCP_ROUND;
    DwmSetWindowAttribute(ui->hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &cornerPref, sizeof(cornerPref));

    ui->lbl_status = CreateWindowExW(0, L"STATIC", L"",
        WS_CHILD | WS_VISIBLE | SS_LEFT | SS_ENDELLIPSIS | SS_NOPREFIX,
        0, 0, 10, 10, ui->hwnd, (HMENU)IDC_STATUS_LBL, ui->hinst, NULL);

    ui->btn_primary = CreateWindowExW(0, L"BUTTON", L"Sign in to ParaAir Cloud",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_OWNERDRAW,
        0, 0, 10, 10, ui->hwnd, (HMENU)IDC_PRIMARY_BTN, ui->hinst, NULL);

    ui->lbl_drive = CreateWindowExW(0, L"STATIC", L"Drive",
        WS_CHILD | WS_VISIBLE | SS_LEFT,
        0, 0, 10, 10, ui->hwnd, (HMENU)IDC_DRIVE_LBL, ui->hinst, NULL);
    ui->combo_drive = CreateWindowExW(0, L"COMBOBOX", NULL,
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | CBS_DROPDOWNLIST | WS_VSCROLL,
        0, 0, 10, 10, ui->hwnd, (HMENU)IDC_DRIVE_COMBO, ui->hinst, NULL);

    ui->lbl_letter = CreateWindowExW(0, L"STATIC", L"Letter",
        WS_CHILD | WS_VISIBLE | SS_LEFT,
        0, 0, 10, 10, ui->hwnd, (HMENU)IDC_LETTER_LBL, ui->hinst, NULL);
    ui->combo_letter = CreateWindowExW(0, L"COMBOBOX", NULL,
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | CBS_DROPDOWNLIST | WS_VSCROLL,
        0, 0, 10, 10, ui->hwnd, (HMENU)IDC_LETTER_COMBO, ui->hinst, NULL);
    for (int i = 0; i < 6; i++) {
        SendMessageW(ui->combo_letter, CB_ADDSTRING, 0, (LPARAM)kDriveLetters[i]);
    }
    SendMessageW(ui->combo_letter, CB_SETCURSEL, 0, 0);

    ui->btn_secondary = CreateWindowExW(0, L"BUTTON", L"Connect",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_OWNERDRAW,
        0, 0, 10, 10, ui->hwnd, (HMENU)IDC_SECONDARY_BTN, ui->hinst, NULL);
    ui->btn_account = CreateWindowExW(0, L"BUTTON", L"Account",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_OWNERDRAW,
        0, 0, 10, 10, ui->hwnd, (HMENU)IDC_ACCOUNT_BTN, ui->hinst, NULL);
    ui->btn_refresh = CreateWindowExW(0, L"BUTTON", L"Refresh",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_OWNERDRAW,
        0, 0, 10, 10, ui->hwnd, (HMENU)IDC_REFRESH_BTN, ui->hinst, NULL);

    ui->chk_autostart = CreateWindowExW(0, L"BUTTON", L"Start ParaAir when I sign in to Windows",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_AUTOCHECKBOX,
        0, 0, 10, 10, ui->hwnd, (HMENU)IDC_AUTOSTART_CHK, ui->hinst, NULL);

    ui->btn_signout = CreateWindowExW(0, L"BUTTON", L"Sign out",
        WS_CHILD | WS_TABSTOP | BS_OWNERDRAW,
        0, 0, 10, 10, ui->hwnd, (HMENU)IDC_SIGNOUT_BTN, ui->hinst, NULL);
    ui->btn_quit = CreateWindowExW(0, L"BUTTON", L"Quit ParaAir",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_OWNERDRAW,
        0, 0, 10, 10, ui->hwnd, (HMENU)IDC_QUIT_BTN, ui->hinst, NULL);

    layout_controls(ui, cw);
    register_tray_icon(ui);

    sync_controls(ui);
    position_panel_window(ui, 0);

    if (on_ready) on_ready(user_ctx, ui);

    MSG m;
    while (GetMessageW(&m, NULL, 0, 0) > 0) {
        if (!IsDialogMessageW(ui->hwnd, &m)) {
            TranslateMessage(&m);
            DispatchMessageW(&m);
        }
    }

    Shell_NotifyIconW(NIM_DELETE, &ui->nid);
    DeleteObject(ui->font_title);
    DeleteObject(ui->font_body);
    DeleteObject(ui->font_bold);
    DeleteObject(ui->font_small);
    DeleteObject(ui->brush_bg);
    DeleteCriticalSection(&ui->lock);
    free(ui);
    if (mutex) CloseHandle(mutex);
    return 0;
}

void paraair_tray_update(paraair_tray_ui_t *ui, const paraair_tray_state_t *state) {
    if (!ui || !state) return;
    EnterCriticalSection(&ui->lock);
    ui->state = *state;
    LeaveCriticalSection(&ui->lock);
    if (ui->hwnd) PostMessageW(ui->hwnd, WM_APP_REFRESH, 0, 0);
}

void paraair_tray_quit(paraair_tray_ui_t *ui) {
    if (!ui || !ui->hwnd) return;
    PostMessageW(ui->hwnd, WM_APP_QUIT, 0, 0);
}

void paraair_tray_show_message(paraair_tray_ui_t *ui, const char *title_utf8, const char *body_utf8, uint8_t is_error) {
    wchar_t title[256], body[2048];
    utf8_to_wide_buf(title_utf8 ? title_utf8 : "ParaAir", title, 256);
    utf8_to_wide_buf(body_utf8 ? body_utf8 : "", body, 2048);
    MessageBoxW(ui ? ui->hwnd : NULL, body, title,
                MB_OK | (is_error ? MB_ICONERROR : MB_ICONINFORMATION));
}

int32_t paraair_win_open_explorer(const char *path_utf8) {
    if (!path_utf8 || !path_utf8[0]) return 0;
    wchar_t wpath[512];
    utf8_to_wide_buf(path_utf8, wpath, 512);
    INT_PTR res = (INT_PTR)ShellExecuteW(NULL, L"open", L"explorer.exe", wpath, NULL, SW_SHOWNORMAL);
    return res > 32 ? 1 : 0;
}

int32_t paraair_win_get_autostart(void) {
    HKEY key = NULL;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, kRunKeyPath, 0, KEY_READ, &key) != ERROR_SUCCESS) return 0;
    DWORD type = 0, size = 0;
    LONG status = RegQueryValueExW(key, kRunValueName, NULL, &type, NULL, &size);
    RegCloseKey(key);
    return (status == ERROR_SUCCESS && type == REG_SZ && size > 2) ? 1 : 0;
}

int32_t paraair_win_set_autostart(uint8_t enabled) {
    HKEY key = NULL;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, kRunKeyPath, 0, NULL, 0, KEY_WRITE, NULL, &key, NULL) != ERROR_SUCCESS) {
        return 0;
    }
    LONG status;
    if (enabled) {
        wchar_t exe[MAX_PATH];
        DWORD len = GetModuleFileNameW(NULL, exe, MAX_PATH);
        if (len == 0 || len >= MAX_PATH) { RegCloseKey(key); return 0; }
        wchar_t quoted[MAX_PATH + 4];
        wsprintfW(quoted, L"\"%s\"", exe);
        status = RegSetValueExW(key, kRunValueName, 0, REG_SZ,
                                (const BYTE *)quoted, (DWORD)((wcslen(quoted) + 1) * sizeof(wchar_t)));
    } else {
        status = RegDeleteValueW(key, kRunValueName);
        if (status == ERROR_FILE_NOT_FOUND) status = ERROR_SUCCESS;
    }
    RegCloseKey(key);
    return status == ERROR_SUCCESS ? 1 : 0;
}

int32_t paraair_win_cleanup_uninstall(void) {
    int32_t reg_ok = paraair_win_set_autostart(0);
    UINT quitMsg = RegisterWindowMessageW(kQuitWindowMessage);
    HWND existing = FindWindowW(kWindowClass, NULL);
    if (existing) {
        if (quitMsg == 0) return 1;
        DWORD pid = 0;
        GetWindowThreadProcessId(existing, &pid);
        HANDLE proc = pid != 0 ? OpenProcess(SYNCHRONIZE, FALSE, pid) : NULL;
        if (!PostMessageW(existing, quitMsg, 0, 0) && IsWindow(existing)) {
            if (proc) CloseHandle(proc);
            return 1;
        }
        if (proc) {
            DWORD waited = WaitForSingleObject(proc, 30000);
            CloseHandle(proc);
            if (waited != WAIT_OBJECT_0) return 1;
        } else {
            for (int i = 0; i < 300 && IsWindow(existing); i++) {
                Sleep(100);
            }
            if (IsWindow(existing)) return 1;
        }
    }
    return reg_ok ? 0 : 1;
}

#else /* Non-Windows host stub so SwiftPM builds and unit-tests cleanly on macOS/Linux */

int32_t paraair_tray_run(const paraair_tray_state_t *initial_state,
                         paraair_tray_ready_fn on_ready,
                         paraair_tray_action_fn on_action,
                         void *user_ctx) {
    (void)initial_state; (void)on_ready; (void)on_action; (void)user_ctx;
    return 1;
}

void paraair_tray_update(paraair_tray_ui_t *ui, const paraair_tray_state_t *state) {
    (void)ui; (void)state;
}

void paraair_tray_quit(paraair_tray_ui_t *ui) {
    (void)ui;
}

void paraair_tray_show_message(paraair_tray_ui_t *ui, const char *title_utf8, const char *body_utf8, uint8_t is_error) {
    (void)ui; (void)title_utf8; (void)body_utf8; (void)is_error;
}

int32_t paraair_win_open_explorer(const char *path_utf8) {
    (void)path_utf8;
    return 0;
}

int32_t paraair_win_get_autostart(void) {
    return 0;
}

int32_t paraair_win_set_autostart(uint8_t enabled) {
    (void)enabled;
    return 0;
}

int32_t paraair_win_cleanup_uninstall(void) {
    return 0;
}

#endif
