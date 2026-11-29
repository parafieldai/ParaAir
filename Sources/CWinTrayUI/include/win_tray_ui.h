#ifndef PARAAIR_WIN_TRAY_UI_H
#define PARAAIR_WIN_TRAY_UI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct paraair_tray_ui paraair_tray_ui_t;

typedef enum paraair_tray_status_tone {
    PARAAIR_TONE_IDLE = 0,
    PARAAIR_TONE_CONNECTED = 1,
    PARAAIR_TONE_BUSY = 2,
    PARAAIR_TONE_WARNING = 3
} paraair_tray_status_tone_t;

typedef enum paraair_tray_action {
    PARAAIR_ACTION_PRIMARY = 1,
    PARAAIR_ACTION_TOGGLE_CONNECT = 2,
    PARAAIR_ACTION_OPEN_EXPLORER = 3,
    PARAAIR_ACTION_SIGN_IN = 4,
    PARAAIR_ACTION_SIGN_OUT = 5,
    PARAAIR_ACTION_OPEN_ACCOUNT = 6,
    PARAAIR_ACTION_INSTALL_WINFSP = 7,
    PARAAIR_ACTION_REFRESH = 8,
    PARAAIR_ACTION_SELECT_DRIVE = 9,
    PARAAIR_ACTION_SELECT_LETTER = 10,
    PARAAIR_ACTION_TOGGLE_AUTOSTART = 11,
    PARAAIR_ACTION_ABOUT = 12,
    PARAAIR_ACTION_QUIT = 13
} paraair_tray_action_t;

#define PARAAIR_TRAY_MAX_DRIVES 32

typedef struct paraair_tray_state {
    char title[128];
    char status_text[192];
    char primary_label[64];
    char secondary_label[64];
    char account_text[128];
    char tray_tooltip[128];
    char mount_point[32];
    int32_t tone;                /* paraair_tray_status_tone_t */
    uint8_t primary_enabled;
    uint8_t secondary_enabled;
    uint8_t is_mounted;
    uint8_t is_signed_in;
    uint8_t winfsp_installed;
    uint8_t autostart_enabled;
    int32_t drive_count;
    int32_t selected_drive_index;
    char drive_names[PARAAIR_TRAY_MAX_DRIVES][96];
    int32_t selected_letter_index; /* 0 = Auto, 1 = P:, 2 = Q:, 3 = R:, 4 = S:, 5 = Z: */
} paraair_tray_state_t;

typedef void (*paraair_tray_action_fn)(void *user_ctx, int32_t action, int32_t arg);

/* Creates the single-instance Win32 tray icon + ParaAir panel window and enters its message loop.
 * `on_ready` is invoked once the UI handle is created so Swift can push state updates via
 * `paraair_tray_update`. Returns 0 on normal exit, 2 if another instance is already running. */
typedef void (*paraair_tray_ready_fn)(void *user_ctx, paraair_tray_ui_t *ui);

int32_t paraair_tray_run(
    const paraair_tray_state_t *initial_state,
    paraair_tray_ready_fn on_ready,
    paraair_tray_action_fn on_action,
    void *user_ctx
);

/* Thread-safe state update: copies `state` and refreshes the tray tooltip, menu, and window. */
void paraair_tray_update(paraair_tray_ui_t *ui, const paraair_tray_state_t *state);

/* Thread-safe request to close the UI message loop cleanly. */
void paraair_tray_quit(paraair_tray_ui_t *ui);

/* Shows a native modal info box (used for About / WinFsp FLOSS attribution or errors). */
void paraair_tray_show_message(paraair_tray_ui_t *ui, const char *title_utf8, const char *body_utf8, uint8_t is_error);

/* Opens a Windows folder or drive root (e.g. "P:\\") in File Explorer. */
int32_t paraair_win_open_explorer(const char *path_utf8);

/* Reads/writes HKCU\Software\Microsoft\Windows\CurrentVersion\Run\ParaAir. */
int32_t paraair_win_get_autostart(void);
int32_t paraair_win_set_autostart(uint8_t enabled);
int32_t paraair_win_cleanup_uninstall(void);

#ifdef __cplusplus
}
#endif

#endif /* PARAAIR_WIN_TRAY_UI_H */
