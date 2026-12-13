# Venture：Meta Quest PC VR 模拟器（打包见 packages/venture.nix，上游预编译 Linux 压缩包）。
# 经 steamvr-netns 启动，Steam 走「Steam（UU 加速）」时可自动进入 uu 空间连接 SteamVR；
# 如需在 Steam 跑于 uu 空间时仍走宿主 FlClash 代理登录 Meta / 下载游戏，运行 `VENTURE_HOST_NET=1 venture`。
{ pkgs, steamvrNetns, ... }:

{
  environment.systemPackages = [
    (pkgs.callPackage ./packages/venture.nix { inherit steamvrNetns; })
  ];
}
