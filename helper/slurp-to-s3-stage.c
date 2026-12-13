// slurp-to-s3-stage: build the staging folder that the AWS CLI uploads from.
// Called by scripts/backup.sh; reads a NUL-separated list of absolute paths
// (from `find -print0`) on stdin.
//
//   slurp-to-s3-stage link  <source> <staging> [start count]  symlink each file
//   slurp-to-s3-stage clone <source> <staging> [start count]  APFS-clone each file
//   slurp-to-s3-stage size  <source> -         [start count]  add up file sizes
//
// Paths are laid out under <staging> relative to <source>. [start count] picks
// entries start .. start+count-1 of the list (count 0 = to the end), so the
// script can work through a long list in batches.
//
// stdout, one line:  <done> <failed> <bytes> <end>
//   end is 1 when this call reached the end of the list.
// stderr, one line per event (tab-separated, paths relative to <source>):
//   FAIL   <path>  <reason>         couldn't stage this file
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/stat.h>
#include <unistd.h>

static const char *rel_of(const char *path, size_t rootlen) { return path + rootlen + 1; }

// mkdir -p for the folder part of `path` (everything before the last '/').
static int make_parent(char *path) {
  char *last = strrchr(path, '/');
  if (!last) return 0;
  *last = '\0';
  for (char *s = path + 1; *s; s++) {
    if (*s != '/') continue;
    *s = '\0';
    if (mkdir(path, 0755) != 0 && errno != EEXIST) { *s = '/'; *last = '/'; return -1; }
    *s = '/';
  }
  int r = (mkdir(path, 0755) != 0 && errno != EEXIST) ? -1 : 0;
  *last = '/';
  return r;
}

int main(int argc, char **argv) {
  if (argc != 4 && argc != 6) {
    fprintf(stderr, "usage: %s link|clone|size <source> <staging|-> [start count]\n", argv[0]);
    return 2;
  }
  const char *mode = argv[1], *root = argv[2], *staging = argv[3];
  int link_mode = !strcmp(mode, "link"), clone_mode = !strcmp(mode, "clone");
  int size_mode = !strcmp(mode, "size");
  if (!link_mode && !clone_mode && !size_mode) { fprintf(stderr, "unknown mode: %s\n", mode); return 2; }
  long start = argc == 6 ? atol(argv[4]) : 0, count = argc == 6 ? atol(argv[5]) : 0;
  size_t rootlen = strlen(root);

  char *path = NULL, dst[PATH_MAX], lastdir[PATH_MAX] = "";
  size_t cap = 0;
  ssize_t n;
  long index = 0, done = 0, failed = 0;
  long long bytes = 0;
  int end = 1;

  while ((n = getdelim(&path, &cap, '\0', stdin)) > 0) {
    if (path[n - 1] == '\0') n--;
    path[n] = '\0';
    if (n == 0) continue;
    if (index++ < start) continue;
    if (count > 0 && index > start + count) { end = 0; break; }

    if ((size_t)n <= rootlen + 1 || strncmp(path, root, rootlen) || path[rootlen] != '/') {
      fprintf(stderr, "FAIL\t%s\tnot under %s\n", path, root); failed++; continue;
    }
    const char *rel = rel_of(path, rootlen);

    struct stat st;
    if (lstat(path, &st) != 0) { fprintf(stderr, "FAIL\t%s\t%s\n", rel, strerror(errno)); failed++; continue; }
    if (size_mode) { bytes += st.st_size; done++; continue; }

    if (snprintf(dst, sizeof dst, "%s/%s", staging, rel) >= (int)sizeof dst) {
      fprintf(stderr, "FAIL\t%s\tpath too long\n", rel); failed++; continue;
    }
    // Create each folder once: the list comes from find, so files in the same
    // folder arrive together.
    char *slash = strrchr(dst, '/');
    *slash = '\0';
    if (strcmp(dst, lastdir) != 0) {
      *slash = '/';
      if (make_parent(dst) != 0) { fprintf(stderr, "FAIL\t%s\tcan't create staging folder: %s\n", rel, strerror(errno)); failed++; continue; }
      *slash = '\0';
      strlcpy(lastdir, dst, sizeof lastdir);
    }
    *slash = '/';

    if (link_mode) {
      if (symlink(path, dst) != 0) { fprintf(stderr, "FAIL\t%s\t%s\n", rel, strerror(errno)); failed++; continue; }
      done++; bytes += st.st_size;
      continue;
    }

    // clone mode
    if (clonefile(path, dst, CLONE_NOFOLLOW) == 0) { done++; bytes += st.st_size; continue; }
    fprintf(stderr, "FAIL\t%s\t%s\n", rel, strerror(errno));   // vanished, unreadable, ...
    failed++;
  }
  if (n <= 0) end = 1;
  printf("%ld %ld %lld %d\n", done, failed, bytes, end);
  free(path);
  return 0;
}
