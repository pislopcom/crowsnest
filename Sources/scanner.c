// Parallel folder sizes. What makes it fast:
//  - getattrlistbulk returns names and sizes for many files per system call, so no file is stat'ed
//  - every thread works depth-first on its own stack and shares work only when another one is idle
//  - folders live in one flat array where a parent always comes before its children, so adding up
//    the totals is a single backwards loop
#include "scanner.h"
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/vnode.h>
#include <unistd.h>

enum { MAX_DIRS = 1 << 24, BUF = 256 * 1024, PATH_CAP = 16 * 1024, TOP = 50, SHARDS = 64, MAX_THREADS = 32 };

typedef struct { uint32_t *v; size_t n, cap; } stack;
typedef struct arena { struct arena *next; size_t used; char data[]; } arena;
enum { ARENA = 1 << 20 };
typedef struct { pthread_mutex_t lock; uint64_t *keys; size_t n, cap; } shard;

typedef struct {
    pk_scan *s;
    stack local;
    arena *names;
    pk_file top[TOP];      // min-heap on bytes
    int ntop;
    pthread_t thread;
} worker;

struct pk_scan {
    char *root;
    pk_dir *dirs;
    _Atomic uint32_t ndirs;
    _Atomic uint64_t files, bytes;
    _Atomic bool cancel;
    pthread_mutex_t lock;
    pthread_cond_t wake;
    stack shared;
    _Atomic int idle;
    int nthreads;
    bool done;
    shard links[SHARDS];
    worker *workers;
    pk_file top[TOP];
    int ntop;
};

static void *must(void *p) { if (!p) abort(); return p; }

static void push(stack *st, uint32_t d) {
    if (st->n == st->cap) {
        st->cap = st->cap ? st->cap * 2 : 1024;
        st->v = must(realloc(st->v, st->cap * sizeof *st->v));
    }
    st->v[st->n++] = d;
}

static const char *keep(worker *w, const char *s, size_t len) {   // len includes the final zero
    if (!w->names || w->names->used + len > ARENA) {
        arena *a = must(malloc(sizeof(arena) + ARENA));
        a->next = w->names; a->used = 0; w->names = a;
    }
    char *p = w->names->data + w->names->used;
    memcpy(p, s, len);
    w->names->used += len;
    return p;
}

/// True the first time a hard-linked file is seen, so it counts once however many names it has.
static bool first_link(pk_scan *s, uint64_t id) {
    uint64_t h = id * 0x9E3779B97F4A7C15ull;
    shard *sh = &s->links[h >> 58];
    pthread_mutex_lock(&sh->lock);
    if (sh->n * 2 >= sh->cap) {
        size_t cap = sh->cap ? sh->cap * 2 : 1024;
        uint64_t *k = must(calloc(cap, sizeof *k));
        for (size_t i = 0; i < sh->cap; i++) if (sh->keys[i]) {
            size_t j = (sh->keys[i] * 0x9E3779B97F4A7C15ull >> 20) & (cap - 1);
            while (k[j]) j = (j + 1) & (cap - 1);
            k[j] = sh->keys[i];
        }
        free(sh->keys); sh->keys = k; sh->cap = cap;
    }
    size_t j = (h >> 20) & (sh->cap - 1);
    while (sh->keys[j] && sh->keys[j] != id) j = (j + 1) & (sh->cap - 1);
    bool fresh = !sh->keys[j];
    if (fresh) { sh->keys[j] = id; sh->n++; }
    pthread_mutex_unlock(&sh->lock);
    return fresh;
}

static void offer(worker *w, uint64_t bytes, uint32_t dir, const char *name) {
    pk_file *t = w->top;
    int i;
    if (w->ntop < TOP) {
        i = w->ntop++;
        while (i && t[(i - 1) / 2].bytes > bytes) { t[i] = t[(i - 1) / 2]; i = (i - 1) / 2; }
    } else {
        if (bytes <= t[0].bytes) return;
        free(t[0].name);
        i = 0;
        for (int c; (c = 2 * i + 1) < TOP; i = c) {
            if (c + 1 < TOP && t[c + 1].bytes < t[c].bytes) c++;
            if (t[c].bytes >= bytes) break;
            t[i] = t[c];
        }
    }
    t[i] = (pk_file){ bytes, dir, must(strdup(name)) };
}

int pk_path(pk_scan *s, uint32_t dir, char *buf, int cap) {
    // Fill from the end, then move into place.
    int at = cap - 1;
    buf[at] = 0;
    for (uint32_t d = dir; d; d = s->dirs[d].parent) {
        int n = (int)strlen(s->dirs[d].name);
        if (at < n + 1) return 0;
        at -= n; memcpy(buf + at, s->dirs[d].name, n);
        buf[--at] = '/';
    }
    int r = (int)strlen(s->root);
    if (r == 1 && at < cap - 1) r = 0;                 // "/" + "/usr"
    if (at < r) return 0;
    at -= r; memcpy(buf + at, s->root, r);
    memmove(buf, buf + at, cap - at);
    return cap - at - 1;
}

/// open() takes at most PATH_MAX, so very deep folders are opened in steps.
static int open_dir(char *path, int len) {
    const int flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;
    if (len < 1000) return open(path, flags);
    int fd = -1;
    char *p = path;
    while (*p) {
        char *cut = p;
        for (char *q = p; q - p < 900 && *q; ) {
            char *slash = strchr(q + 1, '/');
            char *end = slash ? slash : q + strlen(q);
            if (end - p >= 900 && cut != p) break;
            cut = q = end;
        }
        char saved = *cut;
        *cut = 0;
        int next = fd < 0 ? open(p, flags) : openat(fd, p, flags);
        int err = errno;
        if (fd >= 0) close(fd);
        *cut = saved;
        if (next < 0) { errno = err; return -1; }
        fd = next;
        p = cut;
        while (*p == '/') p++;
    }
    return fd;
}

static void scan_dir(worker *w, uint32_t self, char *buf, char *path) {
    pk_scan *s = w->s;
    int len = pk_path(s, self, path, PATH_CAP);
    int fd = len ? open_dir(path, len) : -1;
    if (fd < 0) {
        if (!len || errno != ENOENT) s->dirs[self].failed = 1;   // ENOENT: deleted meanwhile
        return;
    }
    struct attrlist want = {
        .bitmapcount = ATTR_BIT_MAP_COUNT,
        .commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_FILEID,
        .dirattr = ATTR_DIR_MOUNTSTATUS,
        .fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE,
    };
    uint64_t bytes = 0, files = 0;
    int n;
    while ((n = getattrlistbulk(fd, &want, buf, BUF, 0)) > 0) {
        char *entry = buf;
        for (int i = 0; i < n; i++) {
            char *p = entry;
            uint32_t length, type = 0, mount = 0, nlink = 1;
            uint64_t id = 0, size = 0;
            const char *name = "";
            uint32_t name_len = 1;
            attribute_set_t got;
            memcpy(&length, p, 4); p += 4;
            memcpy(&got, p, sizeof got); p += sizeof got;
            entry += length;
            if (got.commonattr & ATTR_CMN_ERROR) { p += 4; s->dirs[self].failed = 1; }
            if (got.commonattr & ATTR_CMN_NAME) {
                attrreference_t r;
                memcpy(&r, p, sizeof r);
                name = p + r.attr_dataoffset; name_len = r.attr_length;
                p += sizeof r;
            }
            if (got.commonattr & ATTR_CMN_OBJTYPE) { memcpy(&type, p, 4); p += 4; }
            if (got.commonattr & ATTR_CMN_FILEID) { memcpy(&id, p, 8); p += 8; }
            if (type == VDIR) {
                if (got.dirattr & ATTR_DIR_MOUNTSTATUS) memcpy(&mount, p, 4);
                if (mount) continue;                   // other disks and automounts are not this disk's space
                uint32_t d = atomic_fetch_add_explicit(&s->ndirs, 1, memory_order_relaxed);
                if (d >= MAX_DIRS) { s->dirs[self].failed = 1; continue; }
                s->dirs[d].name = keep(w, name, name_len);
                s->dirs[d].parent = self;
                push(&w->local, d);
                continue;
            }
            if (got.fileattr & ATTR_FILE_LINKCOUNT) { memcpy(&nlink, p, 4); p += 4; }
            if (got.fileattr & ATTR_FILE_ALLOCSIZE) { memcpy(&size, p, 8); p += 8; }
            files++;
            if (nlink > 1 && size && !first_link(s, id)) continue;
            bytes += size;
            if (w->ntop < TOP || size > w->top[0].bytes) offer(w, size, self, name);
        }
    }
    if (n < 0) s->dirs[self].failed = 1;
    close(fd);
    s->dirs[self].bytes = bytes;
    s->dirs[self].files = files;
    atomic_fetch_add_explicit(&s->bytes, bytes, memory_order_relaxed);
    atomic_fetch_add_explicit(&s->files, files, memory_order_relaxed);
}

/// Hands the oldest half of this thread's folders, usually the largest subtrees, to idle threads.
static void share(worker *w) {
    pk_scan *s = w->s;
    size_t give = w->local.n / 2;
    pthread_mutex_lock(&s->lock);
    for (size_t i = 0; i < give; i++) push(&s->shared, w->local.v[i]);
    pthread_cond_broadcast(&s->wake);
    pthread_mutex_unlock(&s->lock);
    w->local.n -= give;
    memmove(w->local.v, w->local.v + give, w->local.n * sizeof *w->local.v);
}

/// Waits for shared folders. False once every thread is out of work.
static bool take(worker *w) {
    pk_scan *s = w->s;
    pthread_mutex_lock(&s->lock);
    atomic_fetch_add(&s->idle, 1);
    while (!s->shared.n && !s->done) {
        if (atomic_load(&s->idle) == s->nthreads) {
            s->done = true;
            pthread_cond_broadcast(&s->wake);
        } else pthread_cond_wait(&s->wake, &s->lock);
    }
    bool more = !s->done;
    if (more) {
        atomic_fetch_sub(&s->idle, 1);
        size_t n = (s->shared.n + s->nthreads - 1) / s->nthreads;
        while (n--) push(&w->local, s->shared.v[--s->shared.n]);
    }
    pthread_mutex_unlock(&s->lock);
    return more;
}

static void *work(void *arg) {
    worker *w = arg;
    pk_scan *s = w->s;
    // Never download iCloud files just to measure them.
    setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF);
    char *buf = must(malloc(BUF)), *path = must(malloc(PATH_CAP));
    while (take(w)) {
        while (w->local.n) {
            if (atomic_load_explicit(&s->cancel, memory_order_relaxed)) { w->local.n = 0; break; }
            scan_dir(w, w->local.v[--w->local.n], buf, path);
            if (w->local.n > 1 && atomic_load_explicit(&s->idle, memory_order_relaxed)) share(w);
        }
    }
    free(buf); free(path);
    return NULL;
}

pk_scan *pk_new(const char *root) {
    pk_scan *s = must(calloc(1, sizeof *s));
    s->root = must(strdup(root));
    size_t n = strlen(s->root);
    while (n > 1 && s->root[n - 1] == '/') s->root[--n] = 0;
    // Only address space is reserved here; memory is used as folders are found.
    s->dirs = mmap(NULL, (size_t)MAX_DIRS * sizeof(pk_dir), PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_NORESERVE, -1, 0);
    if (s->dirs == MAP_FAILED) abort();
    s->dirs[0].name = s->root;
    s->ndirs = 1;
    pthread_mutex_init(&s->lock, NULL);
    pthread_cond_init(&s->wake, NULL);
    for (int i = 0; i < SHARDS; i++) pthread_mutex_init(&s->links[i].lock, NULL);
    return s;
}

static int by_size(const void *a, const void *b) {
    uint64_t x = ((const pk_file *)a)->bytes, y = ((const pk_file *)b)->bytes;
    return x < y ? 1 : x > y ? -1 : 0;
}

bool pk_run(pk_scan *s, int threads) {
    if (threads <= 0) threads = (int)sysconf(_SC_NPROCESSORS_ONLN);
    if (threads > MAX_THREADS) threads = MAX_THREADS;
    s->workers = must(calloc(threads, sizeof(worker)));
    push(&s->shared, 0);
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INITIATED, 0);
    s->nthreads = threads;
    for (int i = 0; i < threads; i++) {
        s->workers[i].s = s;
        if (pthread_create(&s->workers[i].thread, &attr, work, &s->workers[i])) abort();
    }
    pthread_attr_destroy(&attr);
    pk_file *all = must(malloc(sizeof(pk_file) * TOP * threads));
    int n = 0;
    for (int i = 0; i < threads; i++) {
        pthread_join(s->workers[i].thread, NULL);
        for (int k = 0; k < s->workers[i].ntop; k++) all[n++] = s->workers[i].top[k];
    }
    qsort(all, n, sizeof *all, by_size);
    for (int i = 0; i < n; i++) if (i < TOP) s->top[s->ntop++] = all[i]; else free(all[i].name);
    free(all);

    uint32_t count = pk_dir_count(s);
    pk_dir *d = s->dirs;
    for (uint32_t i = count; i-- > 1; ) {
        pk_dir *p = &d[d[i].parent];
        p->bytes += d[i].bytes; p->files += d[i].files; p->failed += d[i].failed;
        d[i].next = p->first_child; p->first_child = i;
    }
    return !atomic_load(&s->cancel) && !(count == 1 && d[0].failed);
}

void pk_cancel(pk_scan *s) { atomic_store(&s->cancel, true); }
uint64_t pk_files_seen(pk_scan *s) { return atomic_load_explicit(&s->files, memory_order_relaxed); }
uint64_t pk_bytes_seen(pk_scan *s) { return atomic_load_explicit(&s->bytes, memory_order_relaxed); }
uint32_t pk_dir_count(pk_scan *s) { uint32_t n = atomic_load(&s->ndirs); return n < MAX_DIRS ? n : MAX_DIRS; }
const pk_dir *pk_dirs(pk_scan *s) { return s->dirs; }
int pk_top_files(pk_scan *s, const pk_file **out) { *out = s->top; return s->ntop; }

void pk_free(pk_scan *s) {
    for (int i = 0; s->workers && i < s->nthreads; i++) {
        for (arena *a = s->workers[i].names, *n; a; a = n) { n = a->next; free(a); }
        free(s->workers[i].local.v);
    }
    for (int i = 0; i < s->ntop; i++) free(s->top[i].name);
    for (int i = 0; i < SHARDS; i++) { free(s->links[i].keys); pthread_mutex_destroy(&s->links[i].lock); }
    munmap(s->dirs, (size_t)MAX_DIRS * sizeof(pk_dir));
    pthread_mutex_destroy(&s->lock); pthread_cond_destroy(&s->wake);
    free(s->shared.v); free(s->workers); free(s->root); free(s);
}
