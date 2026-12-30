#pragma once
#include <stdbool.h>
#include <stdint.h>

// One folder. Files are only added up, so a scan of millions of files stays small.
typedef struct {
    const char *name;
    uint64_t bytes;       // space used on disk; includes subfolders once the scan is done
    uint64_t files;       // same
    uint32_t parent;      // the root is folder 0 and its own parent
    uint32_t first_child; // 0 = none
    uint32_t next;        // next sibling, 0 = none
    uint32_t failed;      // could not be read; includes subfolders once the scan is done
} pk_dir;

typedef struct { uint64_t bytes; uint32_t dir; char *name; } pk_file;

typedef struct pk_scan pk_scan;

pk_scan *pk_new(const char *root);
/// Blocks until done. threads = 0 picks a default. Returns false if cancelled or the root is unreadable.
bool pk_run(pk_scan *s, int threads);
void pk_cancel(pk_scan *s);
void pk_free(pk_scan *s);

// Safe to call while the scan runs.
uint64_t pk_files_seen(pk_scan *s);
uint64_t pk_bytes_seen(pk_scan *s);

// Only after pk_run has returned true.
uint32_t pk_dir_count(pk_scan *s);
const pk_dir *pk_dirs(pk_scan *s);
int pk_top_files(pk_scan *s, const pk_file **out);   // largest first
/// Writes the folder's full path. Returns its length, or 0 if it does not fit.
int pk_path(pk_scan *s, uint32_t dir, char *buf, int cap);
