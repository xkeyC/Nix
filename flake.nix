{
  description = "xkeyc 的 NixOS 配置（KDE Plasma + Fcitx5/RIME 雾凇拼音 + FlClash + Home Manager）";

  inputs = {
    # 与当前 nixos-unstable channel 相同的 nixpkgs 提交
    # （nixos-unstable 23bf328）。
    # 升级 nixpkgs：`nix flake update nixpkgs`，然后 `sudo nixos-rebuild switch`。
    nixpkgs.url = "github:NixOS/nixpkgs/23bf3288d87fd6d46b0f2ef6e7050b770839f5d6";

    # comma 的预构建命令索引；更新数据库：nix flake update nix-index-database。
    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # 只用来取比 nixos-unstable 新的个别包：configuration.nix 读这里的 kernels-org.json，同一分支上比 nixos-unstable 新就用它的
    # 版本号和 hash（只在内核带 ntfs 补丁、反正要本地编译时才用，channel 落后时不用干等）。
    # 其余包仍来自上面的 nixpkgs，有 cache。
    # 升级：把提交号换成 master 最新提交（git ls-remote https://github.com/NixOS/nixpkgs refs/heads/master），
    # 再执行 `nix flake update nixpkgs-master`。
    nixpkgs-master = {
      url = "github:NixOS/nixpkgs/5340fb92eac110d69565625f2d0199bd74f00fd8";
      flake = false;
    };

    # 只用来取 claude-code：nixos-unstable 的版本落后时用 master 的 package.nix（官方二进制下载，不本地编译），见 nixos/home-manager.nix。
    # 和 nixpkgs-master 分开，升级它不会连带换内核。
    # 升级：把提交号换成 master 最新提交（git ls-remote https://github.com/NixOS/nixpkgs refs/heads/master），
    # 再执行 `nix flake update nixpkgs-claude-code`。
    nixpkgs-claude-code = {
      url = "github:NixOS/nixpkgs/879fe31ce24ec1a252bb4c30a9782f14dc5f6053";
      flake = false;
    };

    # Star Citizen 的 Wine 环境和 RSI Launcher。
    nix-citizen.url = "github:LovingMelody/nix-citizen";

    linuxqq-wayland-fix = {
      url = "github:SHORiN-KiWATA/linuxqq-wayland-fix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # 以下三个原先拷贝在 ./vendor/，现在改为引用同一提交的线上源码（与原来的 vendor 目录逐个文件相同）。
    # 都用 flake = false 按源码目录导入，行为与原来直接 import 相同。
    # 升级：修改 url 里的提交号（或者去掉提交号，再执行 `nix flake update <名字>`）。
    home-manager = {
      url = "github:nix-community/home-manager/6249d08823f93dc35cb6fdfaeab58acce9de216a";
      flake = false;
    };

    # Chaos HDR 的 fork，打包和 NixOS 模块都在 fork 的 flake 里。
    # 升级：修改 url 里的提交号，再执行 `nix flake update chaos-hdr`。
    chaos-hdr = {
      url = "github:xkeyC/chaos-hdr/ec2803dfed650bc058536564c64a7b31fd31ce61";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # FlydigiLinux：飞智手柄力回馈扳机（官方 mod）与 DS 模式，打包和 NixOS 模块在它自己的 flake 里。
    # 升级：修改 url 里的提交号，再执行 `nix flake update flydigi-linux`。
    flydigi-linux = {
      url = "github:xkeyC/FlydigiLinux/4b11ab344007b14da04ce60c05afb08868dbad02";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # CapturePlay：采集卡低延迟播放器（补帧、超分、HDR、DLSS NR），打包和 NixOS 模块在它自己的 flake 里。
    # 升级：修改 url 里的提交号，再执行 `nix flake update capture-play`。
    capture-play = {
      url = "github:xkeyC/CapturePlay/24fd15689c620fa7dbeee93cb6e3ff56b320e079";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # SpatialAudioLinux：耳机头部追踪空间音频（Android Head Tracker HID + PipeWire），打包和 NixOS 模块在它自己的 flake 里。
    # 升级：修改 url 里的提交号，再执行 `nix flake update spatial-audio-linux`。
    spatial-audio-linux = {
      url = "github:xkeyC/SpatialAudioLinux/4d551c5c489c16484accc3a157e72b7dc89e75e2";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # pico-connect-linux：PICO Connect (v20.6.7) Linux 服务端、SteamVR Direct-Mode/DP-VR 驱动与 GUI（打包和模块在它自己的 flake 里，本机源码编译，见 nixos/vr/pico-connect.nix），
    # DP-VR 用的 KWin 补丁也从这里取（patches/kwin/，见 nixos/browser-hdr-video.nix）。
    # 升级：修改 url 里的提交号，再执行 `nix flake update pico-connect-linux`。
    pico-connect-linux = {
      url = "github:xkeyC/pico-connect-linux/15500a973a7da8ea663f73d35a22dec905229330";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # ovrport：Quest APK 移植补丁工具（带 PICO Space Pro 兼容修复与 Linux 文件选择器修复），打包在它自己的 flake 里。
    # 升级：修改 url 里的提交号，再执行 `nix flake update ovrport`。
    ovrport = {
      url = "github:xkeyC/ovrport/355a736dae82a1f8a3c4ad79fe845fa1639e5ee4";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # ImmersiveVR：实时 2D 转 3D VR 桌面串流服务端（HDR10 / Pico 深度 / 10-300 Mbps）与原生 OpenXR PCVR 客户端，
    # 打包（含 CUDA 13 + cuDNN 9 + TensorRT 10.16 + ORT 1.30 + models-v0.0.2）和 NixOS 模块在它自己的 flake 里。
    # 升级：修改 url 里的提交号，再执行 `nix flake update immersive-vr`。
    immersive-vr = {
      url = "github:xkeyC/ImmersiveVR/454ae2307679e6da0e517b69c57cc6d24b26f3bb";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # uu-remote-linux（非官方 UU 远程被控端）：用上游自带的 Nix 打包和 NixOS 模块，本地补丁在 nixos/uu-remote.nix 叠加。
    # 锁定在发布 tag v0.2.85。升级：修改 url 里的提交号，再执行 `nix flake update uu-remote-linux`。
    uu-remote-linux = {
      url = "github:VallierDev/uu-remote-linux/cea37f4b96895e60ee6c63b6df53dc2a78ddd6e5";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # WowType：fcitx5 拼音输入法（整句、纠错、学习），用上游 flake 的 nix/package.nix；
    # nixos/input-method.nix 里编译掉语音输入。锁定在发布 tag v0.7.18。
    # 升级：修改 url 里的提交号（release 分支或 tag），再执行 `nix flake update wowtype`。
    wowtype = {
      url = "github:Gloridust/WowType/ac5b98ba6d2eee5c4257ca6443ffa2d2de9db317";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Google Antigravity 的 Nix 打包，只用其中的 CLI（命令 agy，Gemini CLI 的后继），见 nixos/home-manager.nix。
    # 上游每天自动跟进新版本。升级：修改 url 里的提交号，再执行 `nix flake update antigravity-nix`。
    antigravity-nix = {
      url = "github:jacopone/antigravity-nix/052550d077a537af5e9380817d3e2ce2eb2be9d5";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # nixpkgs-xr：只取其中的 proton-rtsp-bin（VRChat 直播流 / 视频播放器补丁的 Proton），见 nixos/vr/proton-rtsp.nix。
    # 升级：修改 url 里的提交号，再执行 `nix flake update nixpkgs-xr`。
    nixpkgs-xr = {
      url = "github:nix-community/nixpkgs-xr/f72ffdfe1fb795b19e9f3051364ce1523cb879d4";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # 隐私配置（密码哈希、邮箱等），目录本身被 .gitignore 忽略；模板见 private.example/。
    # 用 path: 输入是因为 git flake 看不到被忽略的文件。修改 private/ 后执行：
    #   nix flake update private
    private = {
      url = "path:/home/xkeyc/Nix/private";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, home-manager, private, ... }@inputs:
    {
      nixosConfigurations.xkeyc-nixos = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs = { inherit inputs; };
        modules = [
          ./configuration.nix
          inputs.nix-index-database.nixosModules.default
          "${home-manager}/nixos"
          "${private}/default.nix"
        ];
      };
    };
}
