# 本机 NixOS 自定义配置入口。
#
# 由 flake.nix 通过 `nixosConfigurations.xkeyc-nixos` -> configuration.nix
# -> `./nixos/default.nix` 引入。日常改动后用系统命令重建即可：
#   sudo nixos-rebuild switch   # 自动使用本 flake
{
  imports = [
    ./system.nix       # 引导、主机名、网络、时区与语言、固件
    ./nix-settings.nix # allowUnfree、国内镜像与 CUDA 缓存
    ./ccache.nix       # 内核用 ccache 编译（带 ntfs 补丁，没有二进制缓存）
    ./kernel-tuning.nix # CachyOS 的内核调优（sysctl / sysfs / 启动参数，不换内核）
    ./users.nix        # 用户账户（密码哈希在 private/）
    ./shell.nix        # 登录 shell 用 zsh + oh-my-zsh，Claude Code 仍用 bash
    ./ssh.nix          # OpenSSH
    ./nvidia.nix       # NVIDIA 驱动、Docker + 容器工具链、CUDA
    ./gpu-unlock.nix   # RTX 4090 Tensor Core 解锁（默认启用）
    ./desktop.nix      # KDE Plasma 6 + 字体
    ./bluetooth.nix    # 蓝牙（BlueZ）+ LDAC 等高码率编码
    ./storage.nix      # NTFS 数据盘与局域网 SMB 共享
    ./input-method.nix # Fcitx5 + RIME(雾凇拼音)，以及 KWin 启动输入法
    ./dns.nix          # 本地 DNS 分流（局域网 / Headscale / 公网）
    ./power-management.nix # 禁用睡眠/休眠，保留 KDE 自动关屏
    ./flclash-tun.nix  # FlClash TUN 模式的特权 Helper
    ./gaming.nix       # Steam 与 DW-Proton、GE-Proton 兼容工具
    ./waydroid.nix     # Waydroid + NVIDIA 硬件加速（waydroid-nvidia v0.4.0）与 ARM 转译（libndk / libhoudini）
    ./uu-accel.nix     # 网易 UU 加速器（WE-Proton wintun 路由模式 + 独立网络命名空间 uu）
    ./qbittorrent.nix  # qBittorrent Enhanced Edition（独立网络命名空间 qbit，不走 FlClash TUN）
    ./chaos-hdr.nix    # NVIDIA TrueHDR KWin 特效（给 SDR 游戏窗口做 HDR）
    ./flydigi-linux.nix # 飞智 APEX 5 力回馈扳机（官方 mod）与 DS 模式
    ./capture-play.nix  # 采集卡播放器（补帧 / 超分 / HDR / DLSS NR）
    ./spatial-audio-linux.nix # 耳机头部追踪空间音频（WF-1000XM5 头追 + PipeWire 虚拟 7.1）
    ./browser-hdr-video.nix # Brave 的 HDR 视频：KWin 补丁（不截高光）+ NVIDIA VA-API 硬解（B 站 HEVC）
    ./uu-remote.nix    # UU 远程 Linux 被控端（非官方 uu-remote-linux）
    ./sunshine.nix     # Sunshine 游戏串流主机（KMS + NVIDIA）
    ./vr               # SteamVR + Steam Link VR、PICO Connect
    ./home-manager.nix # 用户级软件包（QQ / FlClash）与 Home Manager 设置
    ./dev-toolchains.nix # 开发工具链（Rust / Python / Node / Flutter / Go / C++）+ nix-ld
    ./llm.nix          # 本地 LLM 推理服务（ninfer-all 用户级服务与多模型管理脚本）
  ];

  # 启用 flakes（nixos-rebuild 调用 nix 时会自带 nix-command/flakes 参数）。
  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  # 仅连接 Tailnet 节点；不接收子网路由或 DNS，也不使用或发布出口节点。
  # Tailscale 只为节点添加路由，普通流量继续遵循 FlClash 的策略路由。
  services.tailscale = {
    enable = true;
    openFirewall = true; # 允许 UDP 41641，供节点建立直连
    useRoutingFeatures = "none";
    extraSetFlags = [
      "--accept-dns=false"
      "--accept-routes=false"
      "--exit-node="
      "--advertise-exit-node=false"
      "--advertise-routes="
    ];
  };
}
