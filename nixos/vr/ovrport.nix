# ovrport：Meta Quest APK 移植工具（含 PICO Space Pro / PICO OS 6 开源 OpenXR 分发器与 Linux 文件选择器修复）。
# 提供桌面入口 overport（命令 ovrport / overport）与命令行工具 ovrport-cli，打包位于 xkeyC/ovrport 仓库的 flake 中。
{ inputs, pkgs, ... }:

{
  environment.systemPackages = [
    inputs.ovrport.packages.${pkgs.stdenv.hostPlatform.system}.default
  ];
}
