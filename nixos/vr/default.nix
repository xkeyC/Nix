# VR 相关配置。每个工具一个文件，自己打包的东西放在 ./packages。
# 运行时用 SteamVR，头显（Quest 3）通过 Steam Link 串流。
# ALVR、WiVRn、Monado 的旧配置已删除，需要时从提交 4f5a0fb 的 archive/vr 找回。
{
  imports = [
    ./steamvr.nix      # SteamVR + Steam Link VR（防火墙、vrlink 的 OpenSSL、仪表盘依赖）
    ./pico-connect.nix # PICO Connect Linux（PICO Space Pro 串流 / DP-VR 直连、防火墙放行、USB/uinput udev）
    ./immersive-vr.nix # ImmersiveVR：实时 2D 转 3D 桌面串流服务端（DRM/KMS 特权 wrapper + 13256 端口 + 模型/TRT 运行时）
    ./ovrport.nix      # ovrport：Meta Quest APK 移植工具（PICO Space Pro 兼容修复 + Linux 原生文件选择器）
    ./papertracker.nix # PaperTracker 面捕/眼追（GE-Proton + umu，SteamVR 叠加层）
    ./vivehub.nix      # VIVE Hub：VIVE Ultimate Tracker 配对、建图，带姿态 SDK
    ./vrcx.nix         # VRCX：VRChat 好友/实例管理（上游 AppImage）
    ./truegear.nix     # TrueGear Player：触介体感服控制面板、BLE 守护进程与效果编辑器
    ./venture.nix      # Venture：Meta Quest PC VR 模拟器（OpenXR / SteamVR）
    ./proton-rtsp.nix  # Proton-RTSP：VRChat 直播流（RTSP）/ 视频播放器补丁版 Proton（nixpkgs-xr）
  ];
}
