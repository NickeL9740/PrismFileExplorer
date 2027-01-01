#define _DARWIN_C_SOURCE
#include "prism_fastscan.h"

#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/vnode.h>
#include <time.h>
#include <unistd.h>

#ifndef SF_DATALESS
#define SF_DATALESS 0x40000000
#endif

#define BULK_BUF_SIZE (256 * 1024)
#define NUM_THREADS 8
#define MAX_TOP_FILES 2000
#define EXT_HASH_SIZE 2048

/* Hardlink dedup table keyed by (dev, ino), scoped per scan context */
typedef struct InodeEntry {
    dev_t dev;
    uint64_t ino;
} InodeEntry;

typedef struct InodeSet {
    InodeEntry *entries;
    size_t cap;
    size_t len;
    pthread_mutex_t mu;
} InodeSet;

typedef struct WorkItem {
    prism_fs_dir_t *dir;
    struct WorkItem *next;
} WorkItem;

typedef struct WorkQueue {
    WorkItem *head;
    WorkItem *tail;
    int active;
    bool done;
    pthread_mutex_t mu;
    pthread_cond_t cv;
} WorkQueue;

typedef struct ExtBucket {
    char *ext;
    uint64_t alloc_size;
    uint64_t logical_size;
    uint64_t count;
    struct ExtBucket *next;
} ExtBucket;

typedef struct prism_fastscan_ctx {
    dev_t root_dev;
    dev_t data_dev;
    bool has_data_dev;
    bool root_is_slash;
    bool stay_same_dev;
    const volatile int32_t *cancel_flag;

    InodeSet inodes;
    WorkQueue q;

    uint64_t scanned_files;
    uint64_t scanned_dirs;
    uint64_t scanned_bytes;
    uint64_t perm_errors;

    pthread_mutex_t prog_mu;
    double last_prog_ts;
    prism_fastscan_progress_cb progress_cb;
    void *progress_ctx;

    ExtBucket *ext_map[EXT_HASH_SIZE];
    size_t ext_unique;

    prism_fs_top_file_t *top_files;
    size_t top_len;
} prism_fastscan_ctx_t;

static inline bool is_allowed_dev(const prism_fastscan_ctx_t *ctx, dev_t dev) {
    if (!ctx->stay_same_dev) return true;
    if (dev == ctx->root_dev) return true;
    if (ctx->has_data_dev && dev == ctx->data_dev) return true;
    return false;
}

static bool should_skip_virtual_dir(
    const prism_fastscan_ctx_t *ctx,
    const char *parent_path,
    bool parent_is_root,
    const char *name
) {
    if (parent_is_root) {
        if (strcmp(name, "dev") == 0 || strcmp(name, ".vol") == 0) return true;
        if (ctx->stay_same_dev && strcmp(name, "Volumes") == 0) return true;
        return false;
    }
    if (strcmp(parent_path, "/System/Volumes") == 0) {
        /* macOS APFS Volume Group: /Users, /Applications, /Library are firmlinked into
         * /System/Volumes/Data, so traversing /System/Volumes/Data when scanning / would
         * double-count the entire user volume. Skip virtual/system APFS mounts here. */
        if (strcmp(name, "Data") == 0 ||
            strcmp(name, "Preboot") == 0 ||
            strcmp(name, "VM") == 0 ||
            strcmp(name, "Update") == 0 ||
            strcmp(name, "Recovery") == 0 ||
            strcmp(name, "xarts") == 0 ||
            strcmp(name, "Hardware") == 0 ||
            strcmp(name, "iSCPreboot") == 0 ||
            strcmp(name, "BaseSystem") == 0 ||
            strcmp(name, "FieldService") == 0 ||
            strcmp(name, "FieldServiceDiagnostic") == 0 ||
            strcmp(name, "FieldServiceRepair") == 0) {
            return true;
        }
    }
    return false;
}

static inline bool ctx_is_cancelled(const prism_fastscan_ctx_t *ctx) {
    if (!ctx->cancel_flag) return false;
    return __atomic_load_n((const int32_t *)ctx->cancel_flag, __ATOMIC_RELAXED) != 0;
}

static double now_sec(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec / 1e6;
}

static char *xstrdup(const char *s) {
    if (!s) return NULL;
    size_t n = strlen(s) + 1;
    char *p = (char *)malloc(n);
    if (p) memcpy(p, s, n);
    return p;
}

static char *extract_ext(const char *name) {
    const char *dot = strrchr(name, '.');
    if (!dot || dot == name || dot[1] == '\0') return xstrdup("(none)");
    size_t len = strlen(dot + 1);
    if (len > 16) return xstrdup("(other)");
    char *ext = (char *)malloc(len + 2);
    if (!ext) return NULL;
    ext[0] = '.';
    for (size_t i = 0; i < len; i++) {
        char c = dot[1 + i];
        if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
        ext[1 + i] = c;
    }
    ext[len + 1] = '\0';
    return ext;
}

/* MARK: - InodeSet (per-context hardlink dedup) */

static bool inodes_init(InodeSet *set) {
    set->cap = 16384;
    set->len = 0;
    set->entries = (InodeEntry *)calloc(set->cap, sizeof(InodeEntry));
    if (!set->entries) return false;
    pthread_mutex_init(&set->mu, NULL);
    return true;
}

static void inodes_destroy(InodeSet *set) {
    free(set->entries);
    set->entries = NULL;
    set->cap = 0;
    set->len = 0;
    pthread_mutex_destroy(&set->mu);
}

static inline uint64_t hash_dev_ino(dev_t dev, uint64_t ino) {
    uint64_t mixed = ino ^ ((uint64_t)(uint32_t)dev * 0x9E3779B97F4A7C15ULL);
    return mixed * 11400714819323198485ULL;
}

static bool inodes_insert_if_new(InodeSet *set, dev_t dev, uint64_t ino) {
    if (ino == 0) return true;
    pthread_mutex_lock(&set->mu);
    if (set->len * 2 >= set->cap) {
        size_t new_cap = set->cap * 2;
        InodeEntry *ne = (InodeEntry *)calloc(new_cap, sizeof(InodeEntry));
        if (ne) {
            for (size_t i = 0; i < set->cap; i++) {
                if (set->entries[i].ino != 0) {
                    size_t idx = (size_t)hash_dev_ino(set->entries[i].dev, set->entries[i].ino) & (new_cap - 1);
                    while (ne[idx].ino != 0) idx = (idx + 1) & (new_cap - 1);
                    ne[idx] = set->entries[i];
                }
            }
            free(set->entries);
            set->entries = ne;
            set->cap = new_cap;
        }
    }
    size_t mask = set->cap - 1;
    size_t idx = (size_t)hash_dev_ino(dev, ino) & mask;
    while (set->entries[idx].ino != 0) {
        if (set->entries[idx].ino == ino && set->entries[idx].dev == dev) {
            pthread_mutex_unlock(&set->mu);
            return false;
        }
        idx = (idx + 1) & mask;
    }
    set->entries[idx].dev = dev;
    set->entries[idx].ino = ino;
    set->len++;
    pthread_mutex_unlock(&set->mu);
    return true;
}

/* MARK: - DirNode helpers */

static prism_fs_dir_t *dir_create(const char *name, const char *full_path, int64_t mtime) {
    prism_fs_dir_t *d = (prism_fs_dir_t *)calloc(1, sizeof(prism_fs_dir_t));
    if (!d) return NULL;
    d->name = xstrdup(name);
    d->full_path = xstrdup(full_path);
    d->mtime = mtime;
    if (!d->name || !d->full_path) {
        free(d->name);
        free(d->full_path);
        free(d);
        return NULL;
    }
    return d;
}

static void dir_free(prism_fs_dir_t *d) {
    if (!d) return;
    for (size_t i = 0; i < d->dirs_len; i++) {
        dir_free(d->dirs[i]);
    }
    free(d->dirs);
    for (size_t i = 0; i < d->files_len; i++) {
        free(d->files[i].name);
        free(d->files[i].ext);
    }
    free(d->files);
    free(d->name);
    free(d->full_path);
    free(d);
}

static bool dir_add_subdir(prism_fs_dir_t *parent, prism_fs_dir_t *child) {
    if (parent->dirs_len == parent->dirs_cap) {
        size_t next_cap = parent->dirs_cap ? parent->dirs_cap * 2 : 8;
        prism_fs_dir_t **nd = (prism_fs_dir_t **)realloc(parent->dirs, next_cap * sizeof(prism_fs_dir_t *));
        if (!nd) return false;
        parent->dirs = nd;
        parent->dirs_cap = next_cap;
    }
    parent->dirs[parent->dirs_len++] = child;
    return true;
}

static void dir_add_file(prism_fs_dir_t *parent, const char *name, uint64_t alloc_sz, uint64_t log_sz, int64_t mtime, bool dataless, bool is_symlink) {
    if (parent->files_len == parent->files_cap) {
        size_t next_cap = parent->files_cap ? parent->files_cap * 2 : 16;
        prism_fs_file_t *nf = (prism_fs_file_t *)realloc(parent->files, next_cap * sizeof(prism_fs_file_t));
        if (!nf) return;
        parent->files = nf;
        parent->files_cap = next_cap;
    }
    char *dup_name = xstrdup(name);
    char *dup_ext = extract_ext(name);
    if (!dup_name || !dup_ext) {
        free(dup_name);
        free(dup_ext);
        return;
    }
    prism_fs_file_t *f = &parent->files[parent->files_len++];
    f->name = dup_name;
    f->ext = dup_ext;
    f->alloc_size = alloc_sz;
    f->logical_size = log_sz;
    f->mtime = mtime;
    f->dataless = dataless;
    f->is_symlink = is_symlink;
}

/* MARK: - Work Queue */

static void q_init(WorkQueue *q) {
    memset(q, 0, sizeof(*q));
    pthread_mutex_init(&q->mu, NULL);
    pthread_cond_init(&q->cv, NULL);
}

static void q_destroy(WorkQueue *q) {
    WorkItem *it = q->head;
    while (it) {
        WorkItem *next = it->next;
        free(it);
        it = next;
    }
    q->head = NULL;
    q->tail = NULL;
    pthread_mutex_destroy(&q->mu);
    pthread_cond_destroy(&q->cv);
}

static void q_push(prism_fastscan_ctx_t *ctx, prism_fs_dir_t *dir) {
    WorkItem *it = (WorkItem *)malloc(sizeof(WorkItem));
    if (!it) return;
    it->dir = dir;
    it->next = NULL;
    pthread_mutex_lock(&ctx->q.mu);
    if (ctx->q.tail) ctx->q.tail->next = it;
    else ctx->q.head = it;
    ctx->q.tail = it;
    pthread_cond_signal(&ctx->q.cv);
    pthread_mutex_unlock(&ctx->q.mu);
}

static prism_fs_dir_t *q_pop(prism_fastscan_ctx_t *ctx) {
    pthread_mutex_lock(&ctx->q.mu);
    while (!ctx->q.head) {
        if (ctx->q.active == 0 || ctx_is_cancelled(ctx)) {
            ctx->q.done = true;
            pthread_cond_broadcast(&ctx->q.cv);
            pthread_mutex_unlock(&ctx->q.mu);
            return NULL;
        }
        pthread_cond_wait(&ctx->q.cv, &ctx->q.mu);
        if (ctx->q.done) {
            pthread_mutex_unlock(&ctx->q.mu);
            return NULL;
        }
    }
    if (ctx_is_cancelled(ctx)) {
        ctx->q.done = true;
        pthread_cond_broadcast(&ctx->q.cv);
        pthread_mutex_unlock(&ctx->q.mu);
        return NULL;
    }
    WorkItem *it = ctx->q.head;
    ctx->q.head = it->next;
    if (!ctx->q.head) ctx->q.tail = NULL;
    ctx->q.active++;
    pthread_mutex_unlock(&ctx->q.mu);
    prism_fs_dir_t *d = it->dir;
    free(it);
    return d;
}

static void q_finish_one(prism_fastscan_ctx_t *ctx) {
    pthread_mutex_lock(&ctx->q.mu);
    ctx->q.active--;
    if ((ctx->q.active == 0 && !ctx->q.head) || ctx_is_cancelled(ctx)) {
        ctx->q.done = true;
        pthread_cond_broadcast(&ctx->q.cv);
    }
    pthread_mutex_unlock(&ctx->q.mu);
}

static void maybe_emit_progress(prism_fastscan_ctx_t *ctx, const char *path) {
    if (!ctx->progress_cb) return;
    double t = now_sec();
    if (t - ctx->last_prog_ts < 0.12) return;
    if (pthread_mutex_trylock(&ctx->prog_mu) != 0) return;
    if (t - ctx->last_prog_ts >= 0.12) {
        ctx->last_prog_ts = t;
        uint64_t files = __atomic_load_n(&ctx->scanned_files, __ATOMIC_RELAXED);
        uint64_t bytes = __atomic_load_n(&ctx->scanned_bytes, __ATOMIC_RELAXED);
        ctx->progress_cb(files, bytes, path, ctx->progress_ctx);
    }
    pthread_mutex_unlock(&ctx->prog_mu);
}

/* MARK: - Multi-threaded getattrlistbulk scanner */

static void scan_dir(prism_fastscan_ctx_t *ctx, prism_fs_dir_t *dir, void *buf) {
    if (ctx_is_cancelled(ctx)) return;

    int fd = open(dir->full_path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) {
        __atomic_fetch_add(&ctx->perm_errors, 1, __ATOMIC_RELAXED);
        return;
    }
    if (ctx->stay_same_dev) {
        struct stat dir_st;
        if (fstat(fd, &dir_st) == 0 && !is_allowed_dev(ctx, dir_st.st_dev)) {
            close(fd);
            return;
        }
    }

    __atomic_fetch_add(&ctx->scanned_dirs, 1, __ATOMIC_RELAXED);
    maybe_emit_progress(ctx, dir->full_path);

    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_DEVID |
                    ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME | ATTR_CMN_FLAGS |
                    ATTR_CMN_FILEID;
    al.fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH;

    size_t parent_len = strlen(dir->full_path);
    bool parent_is_root = (parent_len == 1 && dir->full_path[0] == '/');

    for (;;) {
        if (ctx_is_cancelled(ctx)) break;
        int count = getattrlistbulk(fd, &al, buf, BULK_BUF_SIZE, 0);
        if (count <= 0) break;

        char *cursor = (char *)buf;
        for (int i = 0; i < count; i++) {
            if (ctx_is_cancelled(ctx)) break;
            uint32_t entry_len = 0;
            memcpy(&entry_len, cursor, sizeof(uint32_t));
            if (entry_len == 0) break;

            char *p = cursor + sizeof(uint32_t);
            attribute_set_t ret;
            memcpy(&ret, p, sizeof(attribute_set_t));
            p += sizeof(attribute_set_t);

            const char *name = NULL;
            dev_t dev = ctx->root_dev;
            fsobj_type_t objtype = VNON;
            struct timespec mtime = {0, 0};
            uint32_t flags = 0;
            uint64_t fileid = 0;
            uint32_t linkcount = 1;
            off_t alloc_sz = 0;
            off_t data_len = 0;

            if (ret.commonattr & ATTR_CMN_NAME) {
                attrreference_t nr;
                memcpy(&nr, p, sizeof(attrreference_t));
                name = p + nr.attr_dataoffset;
                p += sizeof(attrreference_t);
            }
            if (ret.commonattr & ATTR_CMN_DEVID) {
                memcpy(&dev, p, sizeof(dev_t));
                p += sizeof(dev_t);
            }
            if (ret.commonattr & ATTR_CMN_OBJTYPE) {
                memcpy(&objtype, p, sizeof(fsobj_type_t));
                p += sizeof(fsobj_type_t);
            }
            if (ret.commonattr & ATTR_CMN_MODTIME) {
                memcpy(&mtime, p, sizeof(struct timespec));
                p += sizeof(struct timespec);
            }
            if (ret.commonattr & ATTR_CMN_FLAGS) {
                memcpy(&flags, p, sizeof(uint32_t));
                p += sizeof(uint32_t);
            }
            if (ret.commonattr & ATTR_CMN_FILEID) {
                memcpy(&fileid, p, sizeof(uint64_t));
                p += sizeof(uint64_t);
            }
            if (ret.fileattr & ATTR_FILE_LINKCOUNT) {
                memcpy(&linkcount, p, sizeof(uint32_t));
                p += sizeof(uint32_t);
            }
            if (ret.fileattr & ATTR_FILE_ALLOCSIZE) {
                memcpy(&alloc_sz, p, sizeof(off_t));
                p += sizeof(off_t);
            }
            if (ret.fileattr & ATTR_FILE_DATALENGTH) {
                memcpy(&data_len, p, sizeof(off_t));
                p += sizeof(off_t);
            }

            cursor += entry_len;

            if (!name || name[0] == '\0') continue;
            if (name[0] == '.' && (name[1] == '\0' || (name[1] == '.' && name[2] == '\0'))) continue;

            if (objtype == VDIR) {
                if (!is_allowed_dev(ctx, dev)) continue;
                if (should_skip_virtual_dir(ctx, dir->full_path, parent_is_root, name)) continue;
                if ((flags & SF_DATALESS) != 0) continue;
                size_t nlen = strlen(name);
                char *child_path = (char *)malloc(parent_len + nlen + 2);
                if (!child_path) continue;
                if (parent_is_root) {
                    child_path[0] = '/';
                    memcpy(child_path + 1, name, nlen + 1);
                } else {
                    memcpy(child_path, dir->full_path, parent_len);
                    child_path[parent_len] = '/';
                    memcpy(child_path + parent_len + 1, name, nlen + 1);
                }
                prism_fs_dir_t *sub = dir_create(name, child_path, (int64_t)mtime.tv_sec);
                free(child_path);
                if (sub) {
                    if (dir_add_subdir(dir, sub)) {
                        q_push(ctx, sub);
                    } else {
                        dir_free(sub);
                    }
                }
            } else if (objtype == VREG || objtype == VLNK) {
                bool dataless = (flags & SF_DATALESS) != 0;
                uint64_t u_alloc = (alloc_sz > 0) ? (uint64_t)alloc_sz : 0;
                uint64_t u_log = (data_len > 0) ? (uint64_t)data_len : 0;
                if (dataless || objtype == VLNK) {
                    u_alloc = 0;
                }
                if (linkcount > 1 && objtype == VREG && !dataless) {
                    if (!inodes_insert_if_new(&ctx->inodes, dev, fileid)) {
                        u_alloc = 0;
                    }
                }
                dir_add_file(dir, name, u_alloc, u_log, (int64_t)mtime.tv_sec, dataless, objtype == VLNK);
                __atomic_fetch_add(&ctx->scanned_files, 1, __ATOMIC_RELAXED);
                __atomic_fetch_add(&ctx->scanned_bytes, u_alloc, __ATOMIC_RELAXED);
            }
        }
    }

    close(fd);
}

static void *worker_fn(void *arg) {
    prism_fastscan_ctx_t *ctx = (prism_fastscan_ctx_t *)arg;
    void *buf = malloc(BULK_BUF_SIZE);
    if (!buf) return NULL;
    for (;;) {
        prism_fs_dir_t *d = q_pop(ctx);
        if (!d) break;
        scan_dir(ctx, d, buf);
        q_finish_one(ctx);
    }
    free(buf);
    return NULL;
}

/* MARK: - Per-context aggregation, extensions & top-2000 heap */

static uint32_t fnv1a(const char *s) {
    uint32_t h = 2166136261u;
    while (*s) {
        h ^= (unsigned char)*s++;
        h *= 16777619u;
    }
    return h;
}

static void ext_add(prism_fastscan_ctx_t *ctx, const char *ext, uint64_t alloc_sz, uint64_t log_sz) {
    uint32_t idx = fnv1a(ext) & (EXT_HASH_SIZE - 1);
    for (ExtBucket *b = ctx->ext_map[idx]; b; b = b->next) {
        if (strcmp(b->ext, ext) == 0) {
            b->alloc_size += alloc_sz;
            b->logical_size += log_sz;
            b->count++;
            return;
        }
    }
    ExtBucket *nb = (ExtBucket *)malloc(sizeof(ExtBucket));
    if (!nb) return;
    nb->ext = xstrdup(ext);
    if (!nb->ext) {
        free(nb);
        return;
    }
    nb->alloc_size = alloc_sz;
    nb->logical_size = log_sz;
    nb->count = 1;
    nb->next = ctx->ext_map[idx];
    ctx->ext_map[idx] = nb;
    ctx->ext_unique++;
}

static void top_heap_sift_down(prism_fastscan_ctx_t *ctx, size_t i) {
    for (;;) {
        size_t l = 2 * i + 1, r = 2 * i + 2, s = i;
        if (l < ctx->top_len && ctx->top_files[l].alloc_size < ctx->top_files[s].alloc_size) s = l;
        if (r < ctx->top_len && ctx->top_files[r].alloc_size < ctx->top_files[s].alloc_size) s = r;
        if (s == i) break;
        prism_fs_top_file_t tmp = ctx->top_files[i];
        ctx->top_files[i] = ctx->top_files[s];
        ctx->top_files[s] = tmp;
        i = s;
    }
}

static void top_heap_sift_up(prism_fastscan_ctx_t *ctx, size_t i) {
    while (i > 0) {
        size_t p = (i - 1) / 2;
        if (ctx->top_files[i].alloc_size >= ctx->top_files[p].alloc_size) break;
        prism_fs_top_file_t tmp = ctx->top_files[i];
        ctx->top_files[i] = ctx->top_files[p];
        ctx->top_files[p] = tmp;
        i = p;
    }
}

static void consider_top_file(prism_fastscan_ctx_t *ctx, const prism_fs_dir_t *dir, const prism_fs_file_t *f) {
    if (!ctx->top_files) return;
    if (f->alloc_size == 0 && f->logical_size == 0) return;
    if (ctx->top_len < MAX_TOP_FILES) {
        size_t plen = strlen(dir->full_path), nlen = strlen(f->name);
        char *fp = (char *)malloc(plen + nlen + 2);
        if (!fp) return;
        if (plen == 1 && dir->full_path[0] == '/') {
            fp[0] = '/';
            memcpy(fp + 1, f->name, nlen + 1);
        } else {
            memcpy(fp, dir->full_path, plen);
            fp[plen] = '/';
            memcpy(fp + plen + 1, f->name, nlen + 1);
        }
        ctx->top_files[ctx->top_len].path = fp;
        ctx->top_files[ctx->top_len].name = xstrdup(f->name);
        ctx->top_files[ctx->top_len].ext = xstrdup(f->ext);
        ctx->top_files[ctx->top_len].alloc_size = f->alloc_size;
        ctx->top_files[ctx->top_len].logical_size = f->logical_size;
        ctx->top_files[ctx->top_len].mtime = f->mtime;
        top_heap_sift_up(ctx, ctx->top_len);
        ctx->top_len++;
    } else if (f->alloc_size > ctx->top_files[0].alloc_size) {
        size_t plen = strlen(dir->full_path), nlen = strlen(f->name);
        char *fp = (char *)malloc(plen + nlen + 2);
        if (!fp) return;
        if (plen == 1 && dir->full_path[0] == '/') {
            fp[0] = '/';
            memcpy(fp + 1, f->name, nlen + 1);
        } else {
            memcpy(fp, dir->full_path, plen);
            fp[plen] = '/';
            memcpy(fp + plen + 1, f->name, nlen + 1);
        }
        free(ctx->top_files[0].path);
        free(ctx->top_files[0].name);
        free(ctx->top_files[0].ext);
        ctx->top_files[0].path = fp;
        ctx->top_files[0].name = xstrdup(f->name);
        ctx->top_files[0].ext = xstrdup(f->ext);
        ctx->top_files[0].alloc_size = f->alloc_size;
        ctx->top_files[0].logical_size = f->logical_size;
        ctx->top_files[0].mtime = f->mtime;
        top_heap_sift_down(ctx, 0);
    }
}

static int cmp_dir_desc(const void *a, const void *b) {
    const prism_fs_dir_t *da = *(const prism_fs_dir_t *const *)a;
    const prism_fs_dir_t *db = *(const prism_fs_dir_t *const *)b;
    if (db->total_alloc != da->total_alloc) return (db->total_alloc > da->total_alloc) ? 1 : -1;
    if (db->total_logical != da->total_logical) return (db->total_logical > da->total_logical) ? 1 : -1;
    return strcmp(da->name, db->name);
}

static int cmp_file_desc(const void *a, const void *b) {
    const prism_fs_file_t *fa = (const prism_fs_file_t *)a;
    const prism_fs_file_t *fb = (const prism_fs_file_t *)b;
    if (fb->alloc_size != fa->alloc_size) return (fb->alloc_size > fa->alloc_size) ? 1 : -1;
    if (fb->logical_size != fa->logical_size) return (fb->logical_size > fa->logical_size) ? 1 : -1;
    return strcmp(fa->name, fb->name);
}

static int cmp_ext_desc(const void *a, const void *b) {
    const prism_fs_ext_stat_t *ea = (const prism_fs_ext_stat_t *)a;
    const prism_fs_ext_stat_t *eb = (const prism_fs_ext_stat_t *)b;
    if (eb->alloc_size != ea->alloc_size) return (eb->alloc_size > ea->alloc_size) ? 1 : -1;
    return (eb->count > ea->count) ? 1 : -1;
}

static int cmp_top_desc(const void *a, const void *b) {
    const prism_fs_top_file_t *ta = (const prism_fs_top_file_t *)a;
    const prism_fs_top_file_t *tb = (const prism_fs_top_file_t *)b;
    if (tb->alloc_size != ta->alloc_size) return (tb->alloc_size > ta->alloc_size) ? 1 : -1;
    return strcmp(ta->path, tb->path);
}

static void aggregate_dir(prism_fastscan_ctx_t *ctx, prism_fs_dir_t *d) {
    uint64_t alloc_sum = 0, log_sum = 0, f_sum = 0, d_sum = 0;
    for (size_t i = 0; i < d->dirs_len; i++) {
        aggregate_dir(ctx, d->dirs[i]);
        alloc_sum += d->dirs[i]->total_alloc;
        log_sum += d->dirs[i]->total_logical;
        f_sum += d->dirs[i]->total_files;
        d_sum += 1 + d->dirs[i]->total_dirs;
    }
    for (size_t i = 0; i < d->files_len; i++) {
        alloc_sum += d->files[i].alloc_size;
        log_sum += d->files[i].logical_size;
        f_sum++;
        ext_add(ctx, d->files[i].ext, d->files[i].alloc_size, d->files[i].logical_size);
        consider_top_file(ctx, d, &d->files[i]);
    }
    d->total_alloc = alloc_sum;
    d->total_logical = log_sum;
    d->total_files = f_sum;
    d->total_dirs = d_sum;

    if (d->dirs_len > 1) qsort(d->dirs, d->dirs_len, sizeof(prism_fs_dir_t *), cmp_dir_desc);
    if (d->files_len > 1) qsort(d->files, d->files_len, sizeof(prism_fs_file_t), cmp_file_desc);
}

/* MARK: - Public API */

prism_fastscan_result_t *prism_fastscan_run(
    const char *root_path_in,
    bool stay_same_dev,
    const volatile int32_t *cancel_flag,
    prism_fastscan_progress_cb progress_cb,
    void *progress_ctx,
    int *out_error
) {
    if (out_error) *out_error = PRISM_FASTSCAN_OK;
    if (!root_path_in || root_path_in[0] == '\0') {
        if (out_error) *out_error = PRISM_FASTSCAN_ERR_INVALID_ARG;
        return NULL;
    }

    double t0 = now_sec();
    char resolved[PATH_MAX];
    const char *root_path = realpath(root_path_in, resolved) ? resolved : root_path_in;

    struct stat st;
    if (lstat(root_path, &st) != 0) {
        if (out_error) *out_error = PRISM_FASTSCAN_ERR_STAT_FAILED;
        return NULL;
    }
    if (!S_ISDIR(st.st_mode)) {
        if (out_error) *out_error = PRISM_FASTSCAN_ERR_NOT_DIR;
        return NULL;
    }

    prism_fastscan_ctx_t *ctx = (prism_fastscan_ctx_t *)calloc(1, sizeof(prism_fastscan_ctx_t));
    if (!ctx) {
        if (out_error) *out_error = PRISM_FASTSCAN_ERR_OOM;
        return NULL;
    }

    ctx->root_dev = st.st_dev;
    ctx->root_is_slash = (strcmp(root_path, "/") == 0);
    if (ctx->root_is_slash) {
        struct stat data_st;
        if (stat("/System/Volumes/Data", &data_st) == 0 && S_ISDIR(data_st.st_mode)) {
            ctx->data_dev = data_st.st_dev;
            ctx->has_data_dev = true;
        }
    }
    ctx->stay_same_dev = stay_same_dev;
    ctx->cancel_flag = cancel_flag;
    ctx->progress_cb = progress_cb;
    ctx->progress_ctx = progress_ctx;
    pthread_mutex_init(&ctx->prog_mu, NULL);

    if (!inodes_init(&ctx->inodes)) {
        pthread_mutex_destroy(&ctx->prog_mu);
        free(ctx);
        if (out_error) *out_error = PRISM_FASTSCAN_ERR_OOM;
        return NULL;
    }

    ctx->top_files = (prism_fs_top_file_t *)calloc(MAX_TOP_FILES, sizeof(prism_fs_top_file_t));
    if (!ctx->top_files) {
        inodes_destroy(&ctx->inodes);
        pthread_mutex_destroy(&ctx->prog_mu);
        free(ctx);
        if (out_error) *out_error = PRISM_FASTSCAN_ERR_OOM;
        return NULL;
    }

    q_init(&ctx->q);

    const char *base = strrchr(root_path, '/');
    const char *root_name = (base && base[1] != '\0') ? (base + 1) : root_path;
    prism_fs_dir_t *root = dir_create(root_name, root_path, (int64_t)st.st_mtimespec.tv_sec);
    if (!root) {
        q_destroy(&ctx->q);
        free(ctx->top_files);
        inodes_destroy(&ctx->inodes);
        pthread_mutex_destroy(&ctx->prog_mu);
        free(ctx);
        if (out_error) *out_error = PRISM_FASTSCAN_ERR_OOM;
        return NULL;
    }

    q_push(ctx, root);

    pthread_t threads[NUM_THREADS];
    int spawned = 0;
    for (int i = 0; i < NUM_THREADS; i++) {
        if (pthread_create(&threads[i], NULL, worker_fn, ctx) == 0) {
            spawned++;
        }
    }
    for (int i = 0; i < spawned; i++) {
        pthread_join(threads[i], NULL);
    }

    aggregate_dir(ctx, root);

    prism_fs_ext_stat_t *exts = NULL;
    size_t ei = 0;
    if (ctx->ext_unique > 0) {
        exts = (prism_fs_ext_stat_t *)calloc(ctx->ext_unique, sizeof(prism_fs_ext_stat_t));
        for (int i = 0; i < EXT_HASH_SIZE; i++) {
            ExtBucket *b = ctx->ext_map[i];
            while (b) {
                ExtBucket *next = b->next;
                if (exts && ei < ctx->ext_unique) {
                    exts[ei].ext = b->ext; /* transfer ownership */
                    exts[ei].alloc_size = b->alloc_size;
                    exts[ei].logical_size = b->logical_size;
                    exts[ei].count = b->count;
                    ei++;
                } else {
                    free(b->ext);
                }
                free(b);
                b = next;
            }
            ctx->ext_map[i] = NULL;
        }
        if (exts && ei > 1) {
            qsort(exts, ei, sizeof(prism_fs_ext_stat_t), cmp_ext_desc);
        }
    }

    if (ctx->top_len > 1) {
        qsort(ctx->top_files, ctx->top_len, sizeof(prism_fs_top_file_t), cmp_top_desc);
    }

    prism_fastscan_result_t *res = (prism_fastscan_result_t *)calloc(1, sizeof(prism_fastscan_result_t));
    if (!res) {
        dir_free(root);
        for (size_t i = 0; i < ei; i++) free(exts[i].ext);
        free(exts);
        for (size_t i = 0; i < ctx->top_len; i++) {
            free(ctx->top_files[i].path);
            free(ctx->top_files[i].name);
            free(ctx->top_files[i].ext);
        }
        free(ctx->top_files);
        q_destroy(&ctx->q);
        inodes_destroy(&ctx->inodes);
        pthread_mutex_destroy(&ctx->prog_mu);
        free(ctx);
        if (out_error) *out_error = PRISM_FASTSCAN_ERR_OOM;
        return NULL;
    }

    res->root_path = xstrdup(root_path);
    res->elapsed_ms = (now_sec() - t0) * 1000.0;
    res->total_alloc = root->total_alloc;
    res->total_logical = root->total_logical;
    res->total_files = root->total_files;
    res->total_dirs = root->total_dirs;
    res->permission_errors = __atomic_load_n(&ctx->perm_errors, __ATOMIC_RELAXED);
    res->cancelled = ctx_is_cancelled(ctx);
    res->root = root;
    res->extensions = exts;
    res->extensions_len = ei;
    res->top_files = ctx->top_files; /* transfer ownership */
    res->top_files_len = ctx->top_len;

    q_destroy(&ctx->q);
    inodes_destroy(&ctx->inodes);
    pthread_mutex_destroy(&ctx->prog_mu);
    free(ctx);

    return res;
}

void prism_fastscan_free(prism_fastscan_result_t *res) {
    if (!res) return;
    free(res->root_path);
    dir_free(res->root);
    for (size_t i = 0; i < res->extensions_len; i++) {
        free(res->extensions[i].ext);
    }
    free(res->extensions);
    for (size_t i = 0; i < res->top_files_len; i++) {
        free(res->top_files[i].path);
        free(res->top_files[i].name);
        free(res->top_files[i].ext);
    }
    free(res->top_files);
    free(res);
}

void prism_fastscan_cancel(volatile int32_t *flag) {
    if (flag != NULL) {
        __atomic_store_n((int32_t *)flag, 1, __ATOMIC_RELEASE);
    }
}
