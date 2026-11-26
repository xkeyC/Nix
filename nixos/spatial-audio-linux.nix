# SpatialAudioLinux：用 WF-1000XM5 的头部追踪做空间音频。读耳机的 Android Head Tracker HID（hidraw），
# 在 PipeWire 上把虚拟 7.1 输出设备「Spatial Audio (Head Tracking)」渲染成双耳声，输出跟随耳机的蓝牙输出。
# 打包和模块都在 xkeyC/SpatialAudioLinux 的 flake 里，这里只负责启用。模块会：
#   * 加 udev 规则：只给头追设备（按报告描述符判断）的 hidraw 加 uaccess；
#   * 注册用户服务 spatial-audio-linux（systemctl --user status spatial-audio-linux），登录后自动启动。
# 使用：在声音设置里把默认输出设为「Spatial Audio (Head Tracking)」。托盘耳机图标的菜单里可以重新校准正前方、
# 开关头追和自动回中、切换均衡；命令行是 `spatial-audio-linux recenter` / `toggle` / `status`。
# 耳机重连后约 15 秒姿态收敛，期间声音固定在正前方。
{ inputs, ... }:

{
  imports = [ inputs.spatial-audio-linux.nixosModules.default ];

  programs.spatial-audio-linux.enable = true;
}
