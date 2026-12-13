// 创建由指定用户（owner uid/gid）拥有的持久化 user namespace 与 network namespace，
// 并分别 bind-mount 到 userns_path 和 netns_path。
//
// 这样：
//   * root（uu-netns.service）仍可在 netns 中挂 macvlan、配 iptables 与 DHCP；
//   * Steam 等普通程序经 uu-netns 只进 netns（留在宿主 userns，保持原 uid、零权限）；
//   * 加速器（WE-Proton）经 uu-netns-admin 以 owner 身份同时进入 userns + netns，
//     在无需宿主机 root/capability 的前提下拥有仅限于该 netns 的 CAP_NET_ADMIN。
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <libgen.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static int write_file_str(const char *path, const char *content) {
  int fd = open(path, O_WRONLY | O_CLOEXEC);
  if (fd < 0) return -1;
  size_t len = strlen(content);
  ssize_t n = write(fd, content, len);
  int saved = errno;
  close(fd);
  errno = saved;
  return (n == (ssize_t)len) ? 0 : -1;
}

static int ensure_parent_dir(const char *path) {
  char *copy = strdup(path);
  if (!copy) return -1;
  char *dir = dirname(copy);
  int rc = mkdir(dir, 0755);
  int saved = errno;
  free(copy);
  if (rc != 0 && saved != EEXIST) {
    errno = saved;
    return -1;
  }
  return 0;
}

static int prepare_mountpoint(const char *path) {
  if (ensure_parent_dir(path) != 0) return -1;
  umount2(path, MNT_DETACH);
  unlink(path);
  int fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0444);
  if (fd < 0) return -1;
  close(fd);
  return 0;
}

static int parse_id(const char *s, unsigned long *out) {
  char *end = NULL;
  errno = 0;
  unsigned long v = strtoul(s, &end, 10);
  if (errno != 0 || end == s || *end != '\0') return -1;
  *out = v;
  return 0;
}

int main(int argc, char **argv) {
  if (argc != 5) {
    fprintf(stderr, "usage: %s <uid> <gid> <userns-path> <netns-path>\n", argv[0]);
    return 2;
  }

  unsigned long uid = 0, gid = 0;
  if (parse_id(argv[1], &uid) != 0 || parse_id(argv[2], &gid) != 0) {
    fprintf(stderr, "uu-netns-create: invalid uid/gid\n");
    return 2;
  }
  const char *userns_path = argv[3];
  const char *netns_path = argv[4];

  if (prepare_mountpoint(userns_path) != 0) {
    perror("uu-netns-create: prepare userns path");
    return 1;
  }
  if (prepare_mountpoint(netns_path) != 0) {
    perror("uu-netns-create: prepare netns path");
    return 1;
  }

  int ready_pipe[2], done_pipe[2];
  if (pipe2(ready_pipe, O_CLOEXEC) != 0 || pipe2(done_pipe, O_CLOEXEC) != 0) {
    perror("uu-netns-create: pipe2");
    return 1;
  }

  pid_t pid = fork();
  if (pid < 0) {
    perror("uu-netns-create: fork");
    return 1;
  }

  if (pid == 0) {
    close(ready_pipe[0]);
    close(done_pipe[1]);

    if (setgroups(0, NULL) != 0 ||
        setresgid((gid_t)gid, (gid_t)gid, (gid_t)gid) != 0 ||
        setresuid((uid_t)uid, (uid_t)uid, (uid_t)uid) != 0) {
      perror("uu-netns-create: drop privileges");
      _exit(1);
    }
    // 从 root 降权后内核会清除 dumpable，导致 /proc/self/* 仍归 root 所有，
    // 进入新 userns 后映射为 nobody 而无法写 setgroups / uid_map / gid_map。
    if (prctl(PR_SET_DUMPABLE, 1, 0, 0, 0) != 0) {
      perror("uu-netns-create: prctl(PR_SET_DUMPABLE)");
      _exit(1);
    }

    if (unshare(CLONE_NEWUSER | CLONE_NEWNET) != 0) {
      perror("uu-netns-create: unshare(CLONE_NEWUSER | CLONE_NEWNET)");
      _exit(1);
    }

    char map[64];
    if (write_file_str("/proc/self/setgroups", "deny\n") != 0) {
      perror("uu-netns-create: write setgroups");
      _exit(1);
    }
    snprintf(map, sizeof(map), "0 %lu 1\n", uid);
    if (write_file_str("/proc/self/uid_map", map) != 0) {
      perror("uu-netns-create: write uid_map");
      _exit(1);
    }
    snprintf(map, sizeof(map), "0 %lu 1\n", gid);
    if (write_file_str("/proc/self/gid_map", map) != 0) {
      perror("uu-netns-create: write gid_map");
      _exit(1);
    }

    char ok = 'R';
    if (write(ready_pipe[1], &ok, 1) != 1) _exit(1);
    close(ready_pipe[1]);

    char dummy;
    if (read(done_pipe[0], &dummy, 1) < 0) {
      /* ignore */
    }
    _exit(0);
  }

  close(ready_pipe[1]);
  close(done_pipe[0]);

  char ready = 0;
  ssize_t n = read(ready_pipe[0], &ready, 1);
  close(ready_pipe[0]);
  if (n != 1 || ready != 'R') {
    fprintf(stderr, "uu-netns-create: helper failed to initialize namespaces\n");
    close(done_pipe[1]);
    kill(pid, SIGKILL);
    waitpid(pid, NULL, 0);
    return 1;
  }

  char proc_user[64], proc_net[64];
  snprintf(proc_user, sizeof(proc_user), "/proc/%d/ns/user", (int)pid);
  snprintf(proc_net, sizeof(proc_net), "/proc/%d/ns/net", (int)pid);

  int rc = 0;
  if (mount(proc_user, userns_path, NULL, MS_BIND, NULL) != 0) {
    perror("uu-netns-create: bind-mount userns");
    rc = 1;
  } else if (mount(proc_net, netns_path, NULL, MS_BIND, NULL) != 0) {
    perror("uu-netns-create: bind-mount netns");
    umount2(userns_path, MNT_DETACH);
    unlink(userns_path);
    rc = 1;
  }

  close(done_pipe[1]);
  int status = 0;
  waitpid(pid, &status, 0);
  if (rc == 0 && (!WIFEXITED(status) || WEXITSTATUS(status) != 0)) {
    fprintf(stderr, "uu-netns-create: helper exited abnormally\n");
    return 1;
  }
  return rc;
}
