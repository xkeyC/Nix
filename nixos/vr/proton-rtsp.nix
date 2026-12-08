# Proton-RTSP：基于 Proton 11 的 VRChat 补丁版，修好世界里视频播放器的直播流（RTSP）、MKV/Jellyfin 等媒体播放。
# 来自 nixpkgs-xr 的 proton-rtsp-bin（上游 SpookySkeletons/proton-ge-rtsp 的发布包）。
# Steam 里显示为 "Proton-RTSP"，在 VRChat 的属性 → 兼容性里选它。
{ inputs, pkgs, ... }:

{
  programs.steam.extraCompatPackages = [
    inputs.nixpkgs-xr.packages.${pkgs.stdenv.hostPlatform.system}.proton-rtsp-bin
  ];
}
