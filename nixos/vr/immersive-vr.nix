# ImmersiveVR：实时 2D 转 3D VR 桌面串流服务端（支持 Android OpenXR APK / WebXR 与 HDR10）及原生 PCVR 客户端。
# 打包（含 CUDA 13 + cuDNN 9 + TensorRT 10.16 + ONNX Runtime 1.30 + models-v0.0.2）和 NixOS 模块在 ImmersiveVR 自己的 flake 里。
# 模块会：
#   * 安装 `immersive-vr`（串流服务端）与 `ivr-pcvr`（原生 OpenXR PCVR 客户端）；
#   * 通过 `security.wrappers.ivr-kms-fd` 为 `/run/wrappers/bin/ivr-kms-fd` 授予 `cap_sys_admin+ep`（零拷贝 DRM/KMS + HDR10 采集，消除 Wayland 闪烁）；
#   * 在主机防火墙放行 TCP/UDP 13256（HTTPS/WebSocket 串流与 UDP 局域网发现）；
#   * 注册用户级 systemd 服务 `immersive-vr`（默认按需手动启动：`immersive-vr` 或 `systemctl --user start immersive-vr`）。
# 数据与缓存：~/.local/share/immersive-vr（软链模型、TensorRT 引擎缓存 `models/depth/trt-cache`、自签 TLS 证书 `tls/`）。
{ inputs, ... }:

{
  imports = [ inputs.immersive-vr.nixosModules.default ];

  programs.immersive-vr = {
    enable = true;
    capSysAdmin = true;
    openFirewall = true;
    port = 13256;
    autoStart = false;
  };
}
