// 无特权进入由当前用户拥有的 /run/uu-netns/user 与 /run/netns/uu，
// 再进一个新的挂载命名空间覆盖 /etc/resolv.conf 并隐藏 /run/nscd。
//
// 进程在 userns 内映射为 uid 0，仅对该网络命名空间拥有 CAP_NET_ADMIN（对宿主机零特权），
// 供 WE-Proton 的内置 wintun.dll 与 iphlpapi 写入虚拟网卡和路由。
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mount.h>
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

  int ufd = open("/run/uu-netns/user", O_RDONLY | O_CLOEXEC);
  if (ufd < 0)
    return fail("uu-netns-admin: open /run/uu-netns/user");
  int nfd = open("/run/netns/uu", O_RDONLY | O_CLOEXEC);
  if (nfd < 0)
    return fail("uu-netns-admin: open /run/netns/uu");

  if (setns(ufd, CLONE_NEWUSER) != 0)
    return fail("uu-netns-admin: enter /run/uu-netns/user");
  close(ufd);

  if (setresgid(0, 0, 0) != 0 || setresuid(0, 0, 0) != 0)
    return fail("uu-netns-admin: setresuid/gid 0 in userns");

  if (setns(nfd, CLONE_NEWNET) != 0)
    return fail("uu-netns-admin: enter /run/netns/uu");
  close(nfd);

  if (unshare(CLONE_NEWNS) != 0)
    return fail("uu-netns-admin: unshare mount namespace");
  if (mount(NULL, "/", NULL, MS_REC | MS_SLAVE, NULL) != 0)
    return fail("uu-netns-admin: make / slave");
  const char *resolv = getenv("UU_DNS_INJECT") ? "/etc/netns/uu/resolv-uu.conf"
                                               : "/etc/netns/uu/resolv.conf";
  if (mount(resolv, "/etc/resolv.conf", NULL, MS_BIND, NULL) != 0)
    return fail("uu-netns-admin: bind resolv.conf");
  if (mount("tmpfs", "/run/nscd", "tmpfs", MS_RDONLY | MS_NOSUID | MS_NODEV | MS_NOEXEC,
            "size=4k,mode=0755") != 0 &&
      errno != ENOENT)
    return fail("uu-netns-admin: hide /run/nscd");

  execvp(argv[1], argv + 1);
  perror(argv[1]);
  return 127;
}
