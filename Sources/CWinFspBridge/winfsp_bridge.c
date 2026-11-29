#include "winfsp_bridge.h"

#include <stdlib.h>
#include <string.h>

#ifdef _WIN32

/* Include winfsp.h without WIN32_LEAN_AND_MEAN so <bcrypt.h> defines PNTSTATUS
 * before winfsp.h declares directory-buffering helpers. */
#include <winfsp/winfsp.h>
#include <sddl.h>

struct paraair_winfsp_host {
    FSP_FILE_SYSTEM *fs;
    paraair_winfsp_callbacks_t callbacks;
    void *user_ctx;
    PSECURITY_DESCRIPTOR default_sd;
    DWORD default_sd_size;
};

static char *wide_to_utf8(PCWSTR wide) {
    if (!wide) return NULL;
    int needed = WideCharToMultiByte(CP_UTF8, 0, wide, -1, NULL, 0, NULL, NULL);
    if (needed <= 0) return NULL;
    char *out = (char *)malloc((size_t)needed);
    if (!out) return NULL;
    if (WideCharToMultiByte(CP_UTF8, 0, wide, -1, out, needed, NULL, NULL) <= 0) {
        free(out);
        return NULL;
    }
    return out;
}

static PWSTR utf8_to_wide(const char *utf8) {
    if (!utf8) return NULL;
    int needed = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, NULL, 0);
    if (needed <= 0) return NULL;
    PWSTR out = (PWSTR)malloc((size_t)needed * sizeof(WCHAR));
    if (!out) return NULL;
    if (MultiByteToWideChar(CP_UTF8, 0, utf8, -1, out, needed) <= 0) {
        free(out);
        return NULL;
    }
    return out;
}

static void fill_fsp_file_info(const paraair_winfsp_file_info_t *src, FSP_FSCTL_FILE_INFO *dst) {
    memset(dst, 0, sizeof(*dst));
    dst->FileAttributes = src->file_attributes;
    dst->ReparseTag = src->reparse_tag;
    dst->AllocationSize = src->allocation_size;
    dst->FileSize = src->file_size;
    dst->CreationTime = src->creation_time;
    dst->LastAccessTime = src->last_access_time;
    dst->LastWriteTime = src->last_write_time;
    dst->ChangeTime = src->change_time;
    dst->IndexNumber = src->index_number;
    dst->HardLinks = 0;
    dst->EaSize = 0;
}

static NTSTATUS copy_default_sd(struct paraair_winfsp_host *host,
                                PSECURITY_DESCRIPTOR out_sd,
                                SIZE_T *out_size) {
    if (!out_size) return STATUS_SUCCESS;
    if (!host->default_sd || host->default_sd_size == 0) {
        *out_size = 0;
        return STATUS_SUCCESS;
    }
    if (!out_sd || *out_size < host->default_sd_size) {
        *out_size = host->default_sd_size;
        return STATUS_BUFFER_OVERFLOW;
    }
    memcpy(out_sd, host->default_sd, host->default_sd_size);
    *out_size = host->default_sd_size;
    return STATUS_SUCCESS;
}

/* MARK: - FSP_FILE_SYSTEM_INTERFACE trampolines */

static NTSTATUS cb_get_volume_info(FSP_FILE_SYSTEM *fs, FSP_FSCTL_VOLUME_INFO *vol_info) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.get_volume_info) return STATUS_NOT_IMPLEMENTED;
    paraair_winfsp_volume_info_t info;
    memset(&info, 0, sizeof(info));
    NTSTATUS status = (NTSTATUS)host->callbacks.get_volume_info(host->user_ctx, &info);
    if (!NT_SUCCESS(status)) return status;
    memset(vol_info, 0, sizeof(*vol_info));
    vol_info->TotalSize = info.total_bytes;
    vol_info->FreeSize = info.free_bytes;
    if (info.volume_label[0] != '\0') {
        int chars = MultiByteToWideChar(CP_UTF8, 0, info.volume_label, -1,
                                        vol_info->VolumeLabel, 32);
        if (chars > 1) {
            vol_info->VolumeLabelLength = (UINT16)((chars - 1) * sizeof(WCHAR));
        }
    }
    return STATUS_SUCCESS;
}

static NTSTATUS cb_get_security_by_name(FSP_FILE_SYSTEM *fs, PWSTR file_name,
                                        PUINT32 p_file_attributes,
                                        PSECURITY_DESCRIPTOR sd,
                                        SIZE_T *p_sd_size) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.get_security_by_name) return STATUS_NOT_IMPLEMENTED;
    char *utf8 = wide_to_utf8(file_name);
    if (!utf8) return STATUS_INSUFFICIENT_RESOURCES;
    uint32_t attrs = 0;
    NTSTATUS status = (NTSTATUS)host->callbacks.get_security_by_name(host->user_ctx, utf8, &attrs);
    free(utf8);
    if (!NT_SUCCESS(status)) return status;
    if (p_file_attributes) *p_file_attributes = attrs;
    if (p_sd_size) {
        return copy_default_sd(host, sd, p_sd_size);
    }
    return STATUS_SUCCESS;
}

static NTSTATUS cb_create(FSP_FILE_SYSTEM *fs, PWSTR file_name,
                          UINT32 create_options, UINT32 granted_access,
                          UINT32 file_attributes, PSECURITY_DESCRIPTOR sd,
                          UINT64 allocation_size, PVOID *p_file_context,
                          FSP_FSCTL_FILE_INFO *file_info) {
    (void)sd;
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.create) return STATUS_NOT_IMPLEMENTED;
    char *utf8 = wide_to_utf8(file_name);
    if (!utf8) return STATUS_INSUFFICIENT_RESOURCES;
    uint64_t handle = 0;
    paraair_winfsp_file_info_t info;
    memset(&info, 0, sizeof(info));
    NTSTATUS status = (NTSTATUS)host->callbacks.create(
        host->user_ctx, utf8, create_options, granted_access, file_attributes,
        allocation_size, &handle, &info);
    free(utf8);
    if (!NT_SUCCESS(status)) return status;
    *p_file_context = (PVOID)(uintptr_t)handle;
    if (file_info) fill_fsp_file_info(&info, file_info);
    return STATUS_SUCCESS;
}

static NTSTATUS cb_open(FSP_FILE_SYSTEM *fs, PWSTR file_name,
                        UINT32 create_options, UINT32 granted_access,
                        PVOID *p_file_context, FSP_FSCTL_FILE_INFO *file_info) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.open) return STATUS_NOT_IMPLEMENTED;
    char *utf8 = wide_to_utf8(file_name);
    if (!utf8) return STATUS_INSUFFICIENT_RESOURCES;
    uint64_t handle = 0;
    paraair_winfsp_file_info_t info;
    memset(&info, 0, sizeof(info));
    NTSTATUS status = (NTSTATUS)host->callbacks.open(
        host->user_ctx, utf8, create_options, granted_access, &handle, &info);
    free(utf8);
    if (!NT_SUCCESS(status)) return status;
    *p_file_context = (PVOID)(uintptr_t)handle;
    if (file_info) fill_fsp_file_info(&info, file_info);
    return STATUS_SUCCESS;
}

static NTSTATUS cb_overwrite(FSP_FILE_SYSTEM *fs, PVOID file_context,
                             UINT32 file_attributes, BOOLEAN replace_attributes,
                             UINT64 allocation_size, FSP_FSCTL_FILE_INFO *file_info) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.overwrite) return STATUS_NOT_IMPLEMENTED;
    paraair_winfsp_file_info_t info;
    memset(&info, 0, sizeof(info));
    NTSTATUS status = (NTSTATUS)host->callbacks.overwrite(
        host->user_ctx, (uint64_t)(uintptr_t)file_context, file_attributes,
        replace_attributes ? 1 : 0, allocation_size, &info);
    if (!NT_SUCCESS(status)) return status;
    if (file_info) fill_fsp_file_info(&info, file_info);
    return STATUS_SUCCESS;
}

static VOID cb_cleanup(FSP_FILE_SYSTEM *fs, PVOID file_context, PWSTR file_name, ULONG flags) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.cleanup) return;
    char *utf8 = file_name ? wide_to_utf8(file_name) : NULL;
    host->callbacks.cleanup(host->user_ctx, (uint64_t)(uintptr_t)file_context, utf8, (uint32_t)flags);
    free(utf8);
}

static VOID cb_close(FSP_FILE_SYSTEM *fs, PVOID file_context) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.close) return;
    host->callbacks.close(host->user_ctx, (uint64_t)(uintptr_t)file_context);
}

static NTSTATUS cb_read(FSP_FILE_SYSTEM *fs, PVOID file_context, PVOID buffer,
                        UINT64 offset, ULONG length, PULONG p_bytes_transferred) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.read) return STATUS_NOT_IMPLEMENTED;
    uint32_t transferred = 0;
    NTSTATUS status = (NTSTATUS)host->callbacks.read(
        host->user_ctx, (uint64_t)(uintptr_t)file_context, buffer, offset, (uint32_t)length, &transferred);
    if (p_bytes_transferred) *p_bytes_transferred = (ULONG)transferred;
    return status;
}

static NTSTATUS cb_write(FSP_FILE_SYSTEM *fs, PVOID file_context, PVOID buffer,
                         UINT64 offset, ULONG length,
                         BOOLEAN write_to_eof, BOOLEAN constrained_io,
                         PULONG p_bytes_transferred, FSP_FSCTL_FILE_INFO *file_info) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.write) return STATUS_NOT_IMPLEMENTED;
    uint32_t transferred = 0;
    paraair_winfsp_file_info_t info;
    memset(&info, 0, sizeof(info));
    NTSTATUS status = (NTSTATUS)host->callbacks.write(
        host->user_ctx, (uint64_t)(uintptr_t)file_context, buffer, offset, (uint32_t)length,
        write_to_eof ? 1 : 0, constrained_io ? 1 : 0, &transferred, &info);
    if (p_bytes_transferred) *p_bytes_transferred = (ULONG)transferred;
    if (NT_SUCCESS(status) && file_info) fill_fsp_file_info(&info, file_info);
    return status;
}

static NTSTATUS cb_flush(FSP_FILE_SYSTEM *fs, PVOID file_context, FSP_FSCTL_FILE_INFO *file_info) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.flush) return STATUS_SUCCESS;
    paraair_winfsp_file_info_t info;
    memset(&info, 0, sizeof(info));
    NTSTATUS status = (NTSTATUS)host->callbacks.flush(
        host->user_ctx, (uint64_t)(uintptr_t)file_context, &info);
    if (NT_SUCCESS(status) && file_context && file_info) fill_fsp_file_info(&info, file_info);
    return status;
}

static NTSTATUS cb_get_file_info(FSP_FILE_SYSTEM *fs, PVOID file_context, FSP_FSCTL_FILE_INFO *file_info) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.get_file_info) return STATUS_NOT_IMPLEMENTED;
    paraair_winfsp_file_info_t info;
    memset(&info, 0, sizeof(info));
    NTSTATUS status = (NTSTATUS)host->callbacks.get_file_info(
        host->user_ctx, (uint64_t)(uintptr_t)file_context, &info);
    if (NT_SUCCESS(status) && file_info) fill_fsp_file_info(&info, file_info);
    return status;
}

static NTSTATUS cb_set_basic_info(FSP_FILE_SYSTEM *fs, PVOID file_context,
                                  UINT32 file_attributes, UINT64 creation_time,
                                  UINT64 last_access_time, UINT64 last_write_time,
                                  UINT64 change_time, FSP_FSCTL_FILE_INFO *file_info) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.set_basic_info) return STATUS_NOT_IMPLEMENTED;
    paraair_winfsp_file_info_t info;
    memset(&info, 0, sizeof(info));
    NTSTATUS status = (NTSTATUS)host->callbacks.set_basic_info(
        host->user_ctx, (uint64_t)(uintptr_t)file_context, file_attributes,
        creation_time, last_access_time, last_write_time, change_time, &info);
    if (NT_SUCCESS(status) && file_info) fill_fsp_file_info(&info, file_info);
    return status;
}

static NTSTATUS cb_set_file_size(FSP_FILE_SYSTEM *fs, PVOID file_context,
                                 UINT64 new_size, BOOLEAN set_allocation_size,
                                 FSP_FSCTL_FILE_INFO *file_info) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.set_file_size) return STATUS_NOT_IMPLEMENTED;
    paraair_winfsp_file_info_t info;
    memset(&info, 0, sizeof(info));
    NTSTATUS status = (NTSTATUS)host->callbacks.set_file_size(
        host->user_ctx, (uint64_t)(uintptr_t)file_context, new_size,
        set_allocation_size ? 1 : 0, &info);
    if (NT_SUCCESS(status) && file_info) fill_fsp_file_info(&info, file_info);
    return status;
}

static NTSTATUS cb_can_delete(FSP_FILE_SYSTEM *fs, PVOID file_context, PWSTR file_name) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.can_delete) return STATUS_NOT_IMPLEMENTED;
    char *utf8 = wide_to_utf8(file_name);
    if (!utf8) return STATUS_INSUFFICIENT_RESOURCES;
    NTSTATUS status = (NTSTATUS)host->callbacks.can_delete(
        host->user_ctx, (uint64_t)(uintptr_t)file_context, utf8);
    free(utf8);
    return status;
}

static NTSTATUS cb_set_delete(FSP_FILE_SYSTEM *fs, PVOID file_context,
                              PWSTR file_name, BOOLEAN delete_file) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.set_delete) return STATUS_NOT_IMPLEMENTED;
    char *utf8 = wide_to_utf8(file_name);
    if (!utf8) return STATUS_INSUFFICIENT_RESOURCES;
    NTSTATUS status = (NTSTATUS)host->callbacks.set_delete(
        host->user_ctx, (uint64_t)(uintptr_t)file_context, utf8, delete_file ? 1 : 0);
    free(utf8);
    return status;
}

static NTSTATUS cb_rename(FSP_FILE_SYSTEM *fs, PVOID file_context,
                          PWSTR file_name, PWSTR new_file_name, BOOLEAN replace_if_exists) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.rename) return STATUS_NOT_IMPLEMENTED;
    char *from_utf8 = wide_to_utf8(file_name);
    char *to_utf8 = wide_to_utf8(new_file_name);
    if (!from_utf8 || !to_utf8) {
        free(from_utf8);
        free(to_utf8);
        return STATUS_INSUFFICIENT_RESOURCES;
    }
    NTSTATUS status = (NTSTATUS)host->callbacks.rename(
        host->user_ctx, (uint64_t)(uintptr_t)file_context, from_utf8, to_utf8,
        replace_if_exists ? 1 : 0);
    free(from_utf8);
    free(to_utf8);
    return status;
}

static NTSTATUS cb_get_security(FSP_FILE_SYSTEM *fs, PVOID file_context,
                                PSECURITY_DESCRIPTOR sd, SIZE_T *p_sd_size) {
    (void)file_context;
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host) return STATUS_INVALID_PARAMETER;
    return copy_default_sd(host, sd, p_sd_size);
}

static NTSTATUS cb_set_security(FSP_FILE_SYSTEM *fs, PVOID file_context,
                                SECURITY_INFORMATION security_info,
                                PSECURITY_DESCRIPTOR modification_descriptor) {
    (void)fs; (void)file_context; (void)security_info; (void)modification_descriptor;
    return STATUS_SUCCESS;
}

struct dir_emit_state {
    PVOID buffer;
    ULONG length;
    PULONG bytes_transferred;
};

static int32_t dir_emitter(void *emitter_ctx, const char *name_utf8,
                           const paraair_winfsp_file_info_t *info) {
    struct dir_emit_state *state = (struct dir_emit_state *)emitter_ctx;
    int wlen = MultiByteToWideChar(CP_UTF8, 0, name_utf8, -1, NULL, 0);
    if (wlen <= 1) return 1;
    size_t name_bytes = (size_t)(wlen - 1) * sizeof(WCHAR);
    size_t entry_size = sizeof(FSP_FSCTL_DIR_INFO) + name_bytes;
    if (entry_size > 0xFFFF) return 1;
    FSP_FSCTL_DIR_INFO *dir_info = (FSP_FSCTL_DIR_INFO *)calloc(1, entry_size);
    if (!dir_info) return 0;
    dir_info->Size = (UINT16)entry_size;
    fill_fsp_file_info(info, &dir_info->FileInfo);
    MultiByteToWideChar(CP_UTF8, 0, name_utf8, -1, dir_info->FileNameBuf, wlen - 1);
    BOOLEAN added = FspFileSystemAddDirInfo(dir_info, state->buffer, state->length, state->bytes_transferred);
    free(dir_info);
    return added ? 1 : 0;
}

static NTSTATUS cb_read_directory(FSP_FILE_SYSTEM *fs, PVOID file_context,
                                  PWSTR pattern, PWSTR marker,
                                  PVOID buffer, ULONG length, PULONG p_bytes_transferred) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (!host || !host->callbacks.read_directory) return STATUS_NOT_IMPLEMENTED;
    char *pattern_utf8 = pattern ? wide_to_utf8(pattern) : NULL;
    char *marker_utf8 = marker ? wide_to_utf8(marker) : NULL;
    struct dir_emit_state state = { buffer, length, p_bytes_transferred };
    if (p_bytes_transferred) *p_bytes_transferred = 0;
    NTSTATUS status = (NTSTATUS)host->callbacks.read_directory(
        host->user_ctx, (uint64_t)(uintptr_t)file_context,
        pattern_utf8, marker_utf8, dir_emitter, &state);
    free(pattern_utf8);
    free(marker_utf8);
    if (NT_SUCCESS(status)) {
        FspFileSystemAddDirInfo(NULL, buffer, length, p_bytes_transferred);
    }
    return status;
}

static VOID cb_dispatcher_stopped(FSP_FILE_SYSTEM *fs, BOOLEAN normally) {
    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)fs->UserContext;
    if (host && host->callbacks.dispatcher_stopped) {
        host->callbacks.dispatcher_stopped(host->user_ctx, normally ? 1 : 0);
    }
    FspFileSystemStopServiceIfNecessary(fs, normally);
}

static FSP_FILE_SYSTEM_INTERFACE g_interface = {
    .GetVolumeInfo = cb_get_volume_info,
    .GetSecurityByName = cb_get_security_by_name,
    .Create = cb_create,
    .Open = cb_open,
    .Overwrite = cb_overwrite,
    .Cleanup = cb_cleanup,
    .Close = cb_close,
    .Read = cb_read,
    .Write = cb_write,
    .Flush = cb_flush,
    .GetFileInfo = cb_get_file_info,
    .SetBasicInfo = cb_set_basic_info,
    .SetFileSize = cb_set_file_size,
    .CanDelete = cb_can_delete,
    .Rename = cb_rename,
    .GetSecurity = cb_get_security,
    .SetSecurity = cb_set_security,
    .ReadDirectory = cb_read_directory,
    .SetDelete = cb_set_delete,
    .DispatcherStopped = cb_dispatcher_stopped,
};

/* MARK: - Public bridge API (Windows) */

int32_t paraair_winfsp_is_available(void) {
    return NT_SUCCESS(FspLoad(0)) ? 1 : 0;
}

int32_t paraair_winfsp_mount(const paraair_winfsp_mount_config_t *config,
                             const paraair_winfsp_callbacks_t *callbacks,
                             void *user_ctx,
                             paraair_winfsp_host_t **out_host,
                             uint32_t *out_status) {
    if (!config || !callbacks || !out_host) {
        if (out_status) *out_status = (uint32_t)STATUS_INVALID_PARAMETER;
        return 0;
    }
    NTSTATUS load_status = FspLoad(0);
    if (!NT_SUCCESS(load_status)) {
        if (out_status) *out_status = (uint32_t)load_status;
        return 0;
    }

    struct paraair_winfsp_host *host = (struct paraair_winfsp_host *)calloc(1, sizeof(*host));
    if (!host) {
        if (out_status) *out_status = (uint32_t)STATUS_INSUFFICIENT_RESOURCES;
        return 0;
    }
    host->callbacks = *callbacks;
    host->user_ctx = user_ctx;

    /* Default self-relative security descriptor granting Full Access to SYSTEM, Administrators, and Authenticated Users. */
    ULONG sd_size = 0;
    ConvertStringSecurityDescriptorToSecurityDescriptorW(
        L"O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;AU)",
        SDDL_REVISION_1, &host->default_sd, &sd_size);
    host->default_sd_size = (DWORD)sd_size;

    FSP_FSCTL_VOLUME_PARAMS params;
    memset(&params, 0, sizeof(params));
    params.Version = sizeof(FSP_FSCTL_VOLUME_PARAMS);
    params.SectorSize = config->sector_size ? config->sector_size : 4096;
    params.SectorsPerAllocationUnit = config->sectors_per_alloc_unit ? config->sectors_per_alloc_unit : 1;
    params.MaxComponentLength = config->max_component_length ? config->max_component_length : 255;
    params.FileInfoTimeout = config->file_info_timeout_ms ? config->file_info_timeout_ms : 1000;
    params.CaseSensitiveSearch = 0;
    params.CasePreservedNames = 1;
    params.UnicodeOnDisk = 1;
    params.PersistentAcls = 0;
    params.NamedStreams = 0;
    params.ExtendedAttributes = 0;
    params.ReadOnlyVolume = config->read_only ? 1 : 0;
    params.PostCleanupWhenModifiedOnly = 1;
    params.PassQueryDirectoryPattern = 1;
    params.FlushAndPurgeOnCleanup = 1;

    const char *fs_name_utf8 = (config->filesystem_name && config->filesystem_name[0])
        ? config->filesystem_name : "ParaAir";
    MultiByteToWideChar(CP_UTF8, 0, fs_name_utf8, -1,
                        params.FileSystemName,
                        (int)(sizeof(params.FileSystemName) / sizeof(WCHAR)));

    PWSTR device_path = config->network_drive ? L"" FSP_FSCTL_NET_DEVICE_NAME : L"" FSP_FSCTL_DISK_DEVICE_NAME;
    if (config->network_drive && config->volume_prefix && config->volume_prefix[0]) {
        MultiByteToWideChar(CP_UTF8, 0, config->volume_prefix, -1,
                            params.Prefix,
                            (int)(sizeof(params.Prefix) / sizeof(WCHAR)));
    }

    NTSTATUS status = FspFileSystemCreate(device_path, &params, &g_interface, &host->fs);
    if (!NT_SUCCESS(status)) {
        if (host->default_sd) LocalFree(host->default_sd);
        free(host);
        if (out_status) *out_status = (uint32_t)status;
        return 0;
    }
    host->fs->UserContext = host;

    PWSTR mount_wide = (config->mount_point && config->mount_point[0])
        ? utf8_to_wide(config->mount_point) : NULL;
    status = FspFileSystemSetMountPoint(host->fs, mount_wide);
    free(mount_wide);
    if (!NT_SUCCESS(status)) {
        FspFileSystemDelete(host->fs);
        if (host->default_sd) LocalFree(host->default_sd);
        free(host);
        if (out_status) *out_status = (uint32_t)status;
        return 0;
    }

    status = FspFileSystemStartDispatcher(host->fs, (ULONG)config->thread_count);
    if (!NT_SUCCESS(status)) {
        FspFileSystemRemoveMountPoint(host->fs);
        FspFileSystemDelete(host->fs);
        if (host->default_sd) LocalFree(host->default_sd);
        free(host);
        if (out_status) *out_status = (uint32_t)status;
        return 0;
    }

    *out_host = host;
    if (out_status) *out_status = (uint32_t)STATUS_SUCCESS;
    return 1;
}

size_t paraair_winfsp_get_mount_point(paraair_winfsp_host_t *host, char *buf, size_t buf_len) {
    if (!host || !host->fs || !buf || buf_len == 0) return 0;
    PWSTR mp = FspFileSystemMountPoint(host->fs);
    if (!mp) return 0;
    int written = WideCharToMultiByte(CP_UTF8, 0, mp, -1, buf, (int)buf_len, NULL, NULL);
    return written > 1 ? (size_t)(written - 1) : 0;
}

uint32_t paraair_winfsp_notify(paraair_winfsp_host_t *host,
                               const char *windows_path_utf8,
                               uint32_t filter,
                               uint32_t action) {
    if (!host || !host->fs || !windows_path_utf8) return (uint32_t)STATUS_INVALID_PARAMETER;
    int wlen = MultiByteToWideChar(CP_UTF8, 0, windows_path_utf8, -1, NULL, 0);
    if (wlen <= 1) return (uint32_t)STATUS_INVALID_PARAMETER;
    size_t name_bytes = (size_t)(wlen - 1) * sizeof(WCHAR);
    size_t size = sizeof(FSP_FSCTL_NOTIFY_INFO) + name_bytes;
    if (size > 0xFFFF) return (uint32_t)STATUS_NAME_TOO_LONG;

    NTSTATUS status = FspFileSystemNotifyBegin(host->fs, 500);
    if (!NT_SUCCESS(status)) return (uint32_t)status;

    FSP_FSCTL_NOTIFY_INFO *info = (FSP_FSCTL_NOTIFY_INFO *)calloc(1, size);
    if (!info) {
        FspFileSystemNotifyEnd(host->fs);
        return (uint32_t)STATUS_INSUFFICIENT_RESOURCES;
    }
    info->Size = (UINT16)size;
    info->Filter = filter;
    info->Action = action;
    MultiByteToWideChar(CP_UTF8, 0, windows_path_utf8, -1, info->FileNameBuf, wlen - 1);
    status = FspFileSystemNotify(host->fs, info, size);
    free(info);
    FspFileSystemNotifyEnd(host->fs);
    return (uint32_t)status;
}

void paraair_winfsp_unmount(paraair_winfsp_host_t *host) {
    if (!host) return;
    if (host->fs) {
        FspFileSystemStopDispatcher(host->fs);
        FspFileSystemRemoveMountPoint(host->fs);
        FspFileSystemDelete(host->fs);
        host->fs = NULL;
    }
    if (host->default_sd) {
        LocalFree(host->default_sd);
        host->default_sd = NULL;
    }
    free(host);
}

struct service_bridge_ctx {
    paraair_winfsp_service_start_fn on_start;
    paraair_winfsp_service_stop_fn on_stop;
    void *user_ctx;
};

static NTSTATUS svc_start(FSP_SERVICE *service, ULONG argc, PWSTR *argv) {
    (void)argc; (void)argv;
    struct service_bridge_ctx *ctx = (struct service_bridge_ctx *)service->UserContext;
    if (!ctx || !ctx->on_start) return STATUS_INVALID_PARAMETER;
    return (NTSTATUS)ctx->on_start(ctx->user_ctx);
}

static NTSTATUS svc_stop(FSP_SERVICE *service) {
    struct service_bridge_ctx *ctx = (struct service_bridge_ctx *)service->UserContext;
    if (!ctx || !ctx->on_stop) return STATUS_SUCCESS;
    return (NTSTATUS)ctx->on_stop(ctx->user_ctx);
}

int32_t paraair_winfsp_run_service(const char *service_name_utf8,
                                   paraair_winfsp_service_start_fn on_start,
                                   paraair_winfsp_service_stop_fn on_stop,
                                   void *user_ctx) {
    if (!NT_SUCCESS(FspLoad(0))) return 1;
    PWSTR name_wide = utf8_to_wide(service_name_utf8 ? service_name_utf8 : "ParaAir");
    if (!name_wide) return 1;
    FSP_SERVICE *service = NULL;
    NTSTATUS status = FspServiceCreate(name_wide, svc_start, svc_stop, NULL, &service);
    free(name_wide);
    if (!NT_SUCCESS(status) || !service) return 1;
    struct service_bridge_ctx ctx = { on_start, on_stop, user_ctx };
    service->UserContext = &ctx;
    FspServiceAllowConsoleMode(service);
    status = FspServiceLoop(service);
    ULONG exit_code = FspServiceGetExitCode(service);
    FspServiceDelete(service);
    return NT_SUCCESS(status) ? (int32_t)exit_code : 1;
}

#else /* Non-Windows host stub so Swift targets compile and unit-test on macOS/Linux */

int32_t paraair_winfsp_is_available(void) {
    return 0;
}

int32_t paraair_winfsp_mount(const paraair_winfsp_mount_config_t *config,
                             const paraair_winfsp_callbacks_t *callbacks,
                             void *user_ctx,
                             paraair_winfsp_host_t **out_host,
                             uint32_t *out_status) {
    (void)config; (void)callbacks; (void)user_ctx; (void)out_host;
    if (out_status) *out_status = 0xC00000BBu; /* STATUS_NOT_SUPPORTED */
    return 0;
}

size_t paraair_winfsp_get_mount_point(paraair_winfsp_host_t *host, char *buf, size_t buf_len) {
    (void)host; (void)buf; (void)buf_len;
    return 0;
}

uint32_t paraair_winfsp_notify(paraair_winfsp_host_t *host,
                               const char *windows_path_utf8,
                               uint32_t filter,
                               uint32_t action) {
    (void)host; (void)windows_path_utf8; (void)filter; (void)action;
    return 0xC00000BBu; /* STATUS_NOT_SUPPORTED */
}

void paraair_winfsp_unmount(paraair_winfsp_host_t *host) {
    (void)host;
}

int32_t paraair_winfsp_run_service(const char *service_name_utf8,
                                   paraair_winfsp_service_start_fn on_start,
                                   paraair_winfsp_service_stop_fn on_stop,
                                   void *ctx) {
    (void)service_name_utf8; (void)on_start; (void)on_stop; (void)ctx;
    return 1;
}

#endif
