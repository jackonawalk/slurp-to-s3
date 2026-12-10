/*
 * slurp-to-s3 launcher.
 *
 * launchd runs this tiny program instead of /bin/bash, so that macOS Full Disk
 * Access can be granted to this one binary rather than to bash itself (which
 * would give every bash-based background job on the Mac the same access).
 * macOS attributes file access to the program launchd started; the backup
 * script and the AWS CLI run as its children and inherit that.
 *
 * The script path is fixed at compile time (see scripts/install-agent.sh) and
 * no arguments are accepted, so the binary can't be pointed at another script.
 */
#include <errno.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>

#ifndef SCRIPT_PATH
#error "Build with -DSCRIPT_PATH=\"/absolute/path/to/scripts/backup.sh\""
#endif

extern char **environ;

int main(void) {
  char *const child_argv[] = {"/bin/bash", SCRIPT_PATH, NULL};
  pid_t pid;
  int status;

  int err = posix_spawn(&pid, "/bin/bash", NULL, NULL, child_argv, environ);
  if (err != 0) {
    fprintf(stderr, "slurp-to-s3-backup: can't start %s: %s\n", SCRIPT_PATH, strerror(err));
    return 127;
  }
  while (waitpid(pid, &status, 0) < 0) {
    if (errno != EINTR) {
      perror("slurp-to-s3-backup: waitpid");
      return 127;
    }
  }
  if (WIFEXITED(status)) return WEXITSTATUS(status);
  return 128 + (WIFSIGNALED(status) ? WTERMSIG(status) : 0);
}
