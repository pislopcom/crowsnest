// Command line front end, for checks and speed tests: scan [-t threads] [-l rows] <folder>
#include "../Sources/scanner.h"
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

int main(int argc, char **argv) {
    int threads = 0, rows = 0, c;
    while ((c = getopt(argc, argv, "t:l:")) != -1) {
        if (c == 't') threads = atoi(optarg);
        else if (c == 'l') rows = atoi(optarg);
        else return 2;
    }
    if (optind >= argc) { fprintf(stderr, "usage: scan [-t threads] [-l rows] <folder>\n"); return 2; }
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    pk_scan *s = pk_new(argv[optind]);
    if (!pk_run(s, threads)) { fprintf(stderr, "cannot read %s\n", argv[optind]); return 1; }
    double sec = (clock_gettime_nsec_np(CLOCK_MONOTONIC) - t0) / 1e9;
    const pk_dir *d = pk_dirs(s);
    printf("%llu KB  %llu files  %u folders  %u unreadable  %.3f s  %.0f files/s\n",
           d->bytes / 1024, d->files, pk_dir_count(s), d->failed, sec, d->files / sec);
    const pk_file *f;
    int n = pk_top_files(s, &f);
    char path[16384];
    for (int i = 0; i < n && i < rows; i++)
        printf("%8.1f MB  %s/%s\n", f[i].bytes / 1e6, pk_path(s, f[i].dir, path, sizeof path) ? path : "?", f[i].name);
    pk_free(s);
}
