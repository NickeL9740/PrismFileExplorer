#ifndef PRISM_FASTSCAN_H
#define PRISM_FASTSCAN_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct prism_fs_file {
    char *name;
    char *ext;
    uint64_t alloc_size;
    uint64_t logical_size;
    int64_t mtime;
    bool dataless;
    bool is_symlink;
} prism_fs_file_t;

typedef struct prism_fs_dir {
    char *name;
    char *full_path;
    int64_t mtime;

    struct prism_fs_dir **dirs;
    size_t dirs_len;
    size_t dirs_cap;

    prism_fs_file_t *files;
    size_t files_len;
    size_t files_cap;

    uint64_t total_alloc;
    uint64_t total_logical;
    uint64_t total_files;
    uint64_t total_dirs;
} prism_fs_dir_t;

typedef struct prism_fs_ext_stat {
    char *ext;
    uint64_t alloc_size;
    uint64_t logical_size;
    uint64_t count;
} prism_fs_ext_stat_t;

typedef struct prism_fs_top_file {
    char *path;
    char *name;
    char *ext;
    uint64_t alloc_size;
    uint64_t logical_size;
    int64_t mtime;
} prism_fs_top_file_t;

typedef struct prism_fastscan_result {
    char *root_path;
    double elapsed_ms;
    uint64_t total_alloc;
    uint64_t total_logical;
    uint64_t total_files;
    uint64_t total_dirs;
    uint64_t permission_errors;
    bool cancelled;

    prism_fs_dir_t *root;

    prism_fs_ext_stat_t *extensions;
    size_t extensions_len;

    prism_fs_top_file_t *top_files;
    size_t top_files_len;
} prism_fastscan_result_t;

typedef void (*prism_fastscan_progress_cb)(
    uint64_t scanned_files,
    uint64_t scanned_bytes,
    const char *current_path,
    void *user_ctx
);

/* Error codes returned via out_error */
#define PRISM_FASTSCAN_OK 0
#define PRISM_FASTSCAN_ERR_INVALID_ARG 1
#define PRISM_FASTSCAN_ERR_STAT_FAILED 2
#define PRISM_FASTSCAN_ERR_NOT_DIR 3
#define PRISM_FASTSCAN_ERR_OOM 4

/// Run a reentrant, multi-threaded getattrlistbulk disk scan rooted at `root_path`.
/// - `stay_same_dev`: when true, never crosses volume/mount boundaries.
/// - `cancel_flag`: optional pointer to an integer flag (non-zero cancels cleanly).
/// - `progress_cb`: optional throttled progress callback.
/// - Returns heap-allocated result that MUST be freed with `prism_fastscan_free()`, or NULL on error.
prism_fastscan_result_t *prism_fastscan_run(
    const char *root_path,
    bool stay_same_dev,
    const volatile int32_t *cancel_flag,
    prism_fastscan_progress_cb progress_cb,
    void *progress_ctx,
    int *out_error
);

/// Atomically signal cancellation on a scan's `cancel_flag` (TSan-clean release store).
void prism_fastscan_cancel(volatile int32_t *flag);

/// Release all memory associated with a `prism_fastscan_result_t`.
void prism_fastscan_free(prism_fastscan_result_t *result);

#ifdef __cplusplus
}
#endif

#endif /* PRISM_FASTSCAN_H */
