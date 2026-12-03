// Runs sync.sh as a child and waits for it, so macOS attributes the run to
// YouTubeSync.app. Full Disk Access granted to that app reaches Chrome's
// history and cookies without granting it to /bin/bash.
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>

extern char **environ;

int main(int argc, char *argv[]) {
  const char *home = getenv("HOME");
  if (!home) return 1;
  char script[1024];
  snprintf(script, sizeof script, "%s/youtube-sync/sync.sh", home);

  char **args = calloc((size_t)argc + 2, sizeof *args);
  if (!args) return 1;
  args[0] = "/bin/bash";
  args[1] = script;
  for (int i = 1; i < argc; i++) args[i + 1] = argv[i];

  pid_t pid;
  int err = posix_spawn(&pid, "/bin/bash", NULL, NULL, args, environ);
  if (err) {
    fprintf(stderr, "YouTubeSync: cannot start %s: %s\n", script, strerror(err));
    return 1;
  }
  int status;
  if (waitpid(pid, &status, 0) < 0) return 1;
  return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}
