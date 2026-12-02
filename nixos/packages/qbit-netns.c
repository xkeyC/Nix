// 进入 /run/netns/qbit，再进一个新的挂载命名空间：
//   * 用 /etc/netns/qbit/resolv.conf 盖住 /etc/resolv.conf（主机的 127.0.0.1 在这个网络空间里不通）；
//   * 用空的只读 tmpfs 盖住 /run/nscd，让 glibc 自己查 DNS，不经过主机网络里的 nscd（会走 FlClash）。
// 然后丢掉全部 capability，以当前用户身份运行指定程序。
// 通过 security.wrappers 获得 cap_sys_admin；静态链接，不受 LD_PRELOAD 影响。
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/capability.h>
#include <sched.h>
#include <stdio.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>

static int fail(const char *what) {
  perror(what);
  return 1;
}

int main(int argc, char **argv) {
  if (argc < 2) {
    fprintf(stderr, "usage: %s <program> [args...]\n", argv[0]);
    return 2;
  }

  int fd = open("/run/netns/qbit", O_RDONLY | O_CLOEXEC);
  if (fd < 0 || setns(fd, CLONE_NEWNET) != 0)
    return fail("qbit-netns: enter /run/netns/qbit");
  close(fd);

  if (unshare(CLONE_NEWNS) != 0)
    return fail("qbit-netns: unshare mount namespace");
  // 主机上的新挂载（U 盘等）还能传进来，这里的挂载不会传出去。
  if (mount(NULL, "/", NULL, MS_REC | MS_SLAVE, NULL) != 0)
    return fail("qbit-netns: make / slave");
  if (mount("/etc/netns/qbit/resolv.conf", "/etc/resolv.conf", NULL, MS_BIND, NULL) != 0)
    return fail("qbit-netns: bind resolv.conf");
  if (mount("tmpfs", "/run/nscd", "tmpfs", MS_RDONLY | MS_NOSUID | MS_NODEV | MS_NOEXEC,
            "size=4k,mode=0755") != 0 &&
      errno != ENOENT)
    return fail("qbit-netns: hide /run/nscd");

  struct __user_cap_header_struct header = {_LINUX_CAPABILITY_VERSION_3, 0};
  struct __user_cap_data_struct data[_LINUX_CAPABILITY_U32S_3] = {{0}};
  if (prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0) != 0 ||
      syscall(SYS_capset, &header, data) != 0)
    return fail("qbit-netns: drop capabilities");

  execvp(argv[1], argv + 1);
  perror(argv[1]);
  return 127;
}
