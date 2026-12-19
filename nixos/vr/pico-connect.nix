# PICO Connect Linux：PICO Space Pro / PICO 互联（v20.6.7）Linux 原生串流与 DP-VR 直连服务端。
# 打包和 NixOS 模块都在 pico-connect-linux 自己的 flake 里，这里只负责启用。模块会：
#   * 安装 pico-connect-gui（桌面入口）与 pico-connect-linux，随包编译并附带 SteamVR 驱动 driver_pico_linux.so；
#   * 在主机防火墙放行 TCP 56137（默认串流服务端口）与 UDP 5353（mDNS）、61375 / 61537 / 61735（PICO 局域网广播发现）；
#   * 添加 udev 规则（PICO USB 2d40 / 05c6:9101-9102 与 /dev/uinput 给当前登录用户），加载 uinput。
# 包用模块默认值：按 flake 输入的提交在本机源码编译（跟主线走，release 预编译包落后太多）；cudaSupport 跟随模块默认值（NVIDIA 时带 NVRTC）。
# 升级：把 flake.nix 里的提交号改到上游新提交，再执行 `nix flake update pico-connect-linux`。
# desktopHdr：给 pico-kms-fd 加 CAP_SYS_ADMIN wrapper，HDR 模式的物理显示器读扫描输出缓冲按 HDR 串流（虚拟显示器不受影响）。
# SteamVR 桥接走 ~/.local/share/pico-connect-linux/vr-bridge.sock（Unix 路径套接字，跨 uu-netns / bwrap 可直接通信）。
{ inputs, ... }:

{
  imports = [ inputs.pico-connect-linux.nixosModules.default ];

  programs.pico-connect-linux = {
    enable = true;
    openFirewall = true;
    tcpPort = 56137;
    enableUdevRules = true;
    desktopHdr = true;
  };
}
