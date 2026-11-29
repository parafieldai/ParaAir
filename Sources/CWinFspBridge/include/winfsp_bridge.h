#ifndef PARAAIR_WINFSP_BRIDGE_H
#define PARAAIR_WINFSP_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct paraair_winfsp_host paraair_winfsp_host_t;

typedef struct paraair_winfsp_volume_info {
    uint64_t total_bytes;
    uint64_t free_bytes;
    char volume_label[128]; /* UTF-8, NUL-terminated */
} paraair_winfsp_volume_info_t;

typedef struct paraair_winfsp_file_info {
    uint32_t file_attributes;
    uint32_t reparse_tag;
    uint64_t allocation_size;
    uint64_t file_size;
    uint64_t creation_time;
    uint64_t last_access_time;
    uint64_t last_write_time;
    uint64_t change_time;
    uint64_t index_number;
} paraair_winfsp_file_info_t;

typedef struct paraair_winfsp_mount_config {
    const char *mount_point;         /* UTF-8, e.g. "P:" or "C:\\Mounts\\ParaAir", or NULL for auto drive letter */
    const char *volume_prefix;       /* UTF-8 UNC prefix for network mode, e.g. "\\paraair\\drive", or NULL for disk mode */
    const char *filesystem_name;     /* UTF-8, e.g. "ParaAir" */
    uint16_t sector_size;            /* default 4096 */
    uint16_t sectors_per_alloc_unit; /* default 1 */
    uint16_t max_component_length;   /* default 255 */
    uint32_t file_info_timeout_ms;   /* default 1000 */
    uint32_t thread_count;           /* 0 = WinFsp default */
    uint8_t read_only;
    uint8_t network_drive;
} paraair_winfsp_mount_config_t;

/* Callback invoked by Swift during read_directory to emit each entry into WinFsp's buffer.
 * Returns 1 if the entry fit in the buffer, 0 if the buffer is full (stop iterating). */
typedef int32_t (*paraair_winfsp_dir_emitter_fn)(
    void *emitter_ctx,
    const char *name_utf8,
    const paraair_winfsp_file_info_t *file_info
);

typedef struct paraair_winfsp_callbacks {
    uint32_t (*get_volume_info)(
        void *user_ctx,
        paraair_winfsp_volume_info_t *out_info
    );
    uint32_t (*get_security_by_name)(
        void *user_ctx,
        const char *file_name_utf8,
        uint32_t *out_file_attributes
    );
    uint32_t (*create)(
        void *user_ctx,
        const char *file_name_utf8,
        uint32_t create_options,
        uint32_t granted_access,
        uint32_t file_attributes,
        uint64_t allocation_size,
        uint64_t *out_handle,
        paraair_winfsp_file_info_t *out_info
    );
    uint32_t (*open)(
        void *user_ctx,
        const char *file_name_utf8,
        uint32_t create_options,
        uint32_t granted_access,
        uint64_t *out_handle,
        paraair_winfsp_file_info_t *out_info
    );
    uint32_t (*overwrite)(
        void *user_ctx,
        uint64_t handle,
        uint32_t file_attributes,
        uint8_t replace_attributes,
        uint64_t allocation_size,
        paraair_winfsp_file_info_t *out_info
    );
    void (*cleanup)(
        void *user_ctx,
        uint64_t handle,
        const char *file_name_utf8,
        uint32_t flags
    );
    void (*close)(
        void *user_ctx,
        uint64_t handle
    );
    uint32_t (*read)(
        void *user_ctx,
        uint64_t handle,
        void *buffer,
        uint64_t offset,
        uint32_t length,
        uint32_t *out_bytes_transferred
    );
    uint32_t (*write)(
        void *user_ctx,
        uint64_t handle,
        const void *buffer,
        uint64_t offset,
        uint32_t length,
        uint8_t write_to_eof,
        uint8_t constrained_io,
        uint32_t *out_bytes_transferred,
        paraair_winfsp_file_info_t *out_info
    );
    uint32_t (*flush)(
        void *user_ctx,
        uint64_t handle,
        paraair_winfsp_file_info_t *out_info
    );
    uint32_t (*get_file_info)(
        void *user_ctx,
        uint64_t handle,
        paraair_winfsp_file_info_t *out_info
    );
    uint32_t (*set_basic_info)(
        void *user_ctx,
        uint64_t handle,
        uint32_t file_attributes,
        uint64_t creation_time,
        uint64_t last_access_time,
        uint64_t last_write_time,
        uint64_t change_time,
        paraair_winfsp_file_info_t *out_info
    );
    uint32_t (*set_file_size)(
        void *user_ctx,
        uint64_t handle,
        uint64_t new_size,
        uint8_t set_allocation_size,
        paraair_winfsp_file_info_t *out_info
    );
    uint32_t (*can_delete)(
        void *user_ctx,
        uint64_t handle,
        const char *file_name_utf8
    );
    uint32_t (*set_delete)(
        void *user_ctx,
        uint64_t handle,
        const char *file_name_utf8,
        uint8_t delete_file
    );
    uint32_t (*rename)(
        void *user_ctx,
        uint64_t handle,
        const char *file_name_utf8,
        const char *new_file_name_utf8,
        uint8_t replace_if_exists
    );
    uint32_t (*read_directory)(
        void *user_ctx,
        uint64_t handle,
        const char *pattern_utf8,
        const char *marker_utf8,
        paraair_winfsp_dir_emitter_fn emitter,
        void *emitter_ctx
    );
    void (*dispatcher_stopped)(
        void *user_ctx,
        uint8_t normally
    );
} paraair_winfsp_callbacks_t;

typedef uint32_t (*paraair_winfsp_service_start_fn)(void *ctx);
typedef uint32_t (*paraair_winfsp_service_stop_fn)(void *ctx);

/* Returns 1 when running on Windows and the WinFsp DLL can be loaded, 0 otherwise. */
int32_t paraair_winfsp_is_available(void);

/* Mounts the filesystem and starts the WinFsp dispatcher. Returns 1 on success, 0 on failure. */
int32_t paraair_winfsp_mount(
    const paraair_winfsp_mount_config_t *config,
    const paraair_winfsp_callbacks_t *callbacks,
    void *user_ctx,
    paraair_winfsp_host_t **out_host,
    uint32_t *out_status
);

/* Copies the active mount point (e.g. "Z:") as UTF-8 into `buf`. Returns length or 0. */
size_t paraair_winfsp_get_mount_point(
    paraair_winfsp_host_t *host,
    char *buf,
    size_t buf_len
);

/* Sends a Windows change notification to Explorer/watchers for a modified drive path. */
uint32_t paraair_winfsp_notify(
    paraair_winfsp_host_t *host,
    const char *windows_path_utf8,
    uint32_t filter,
    uint32_t action
);

/* Stops the WinFsp dispatcher, removes the mount point, and frees `host`. */
void paraair_winfsp_unmount(paraair_winfsp_host_t *host);

/* Runs a console or Windows Service Control Manager loop using WinFsp's FspService framework. */
int32_t paraair_winfsp_run_service(
    const char *service_name_utf8,
    paraair_winfsp_service_start_fn on_start,
    paraair_winfsp_service_stop_fn on_stop,
    void *ctx
);

#ifdef __cplusplus
}
#endif

#endif /* PARAAIR_WINFSP_BRIDGE_H */
