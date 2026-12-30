# xkeyc 的 NixOS 配置

一台台式机的完整 NixOS 配置，以 flake 形式管理。机器是 AMD CPU 加 NVIDIA 显卡，带两块 NTFS 数据盘。
桌面用 KDE Plasma 6（Wayland）和中文环境，输入法是 Fcitx5 + 雾凇拼音，用户环境由 Home Manager 管理。
软件源是 nixpkgs unstable，固定在 `flake.lock` 记录的提交上，不会自行变化。

## 目录结构

```
flake.nix                 入口，定义系统 xkeyc-nixos 和所有外部依赖（输入）
configuration.nix         安装时生成的模板，只负责引入下面两项
hardware-configuration.nix  分区挂载与内核模块（安装时自动生成，磁盘 UUID 已移到 private/）
nixos/
  default.nix             模块清单：想知道启用了什么，先看这里
  *.nix                   按主题划分的系统模块，见下表
  packages/               自己打包的软件和补丁
  vr/                     VR：SteamVR + Steam Link、WayVR、VIVE Hub，自己的打包在 vr/packages/
home/xkeyc.nix            用户 xkeyc 的 Home Manager 配置
private.example/          隐私配置的模板（真正的 private/ 不进 git）
```

每个 `.nix` 文件开头都有注释，写明用途、用法和已知问题。本文只做概览。

## 系统组成

| 模块 | 作用 |
|---|---|
| `system.nix` | 引导（systemd-boot，保留最近 4 个版本）、主机名、网络、时区、语言、CPU 微码 |
| `kernel-tuning.nix` | 从 CachyOS 内核搬来的调优：抢占模式 full、THP always + 后台整理、关闭主动内存整理和水位提升、MGLRU 防抖、缩短 EEVDF 时间片 |
| `nix-settings.nix` | 允许安装非自由软件；官方、CUDA 与 nix-citizen 二进制缓存（不用国内镜像，常卡住） |
| `users.nix` | 用户 xkeyc |
| `shell.nix` | 登录 shell 用 zsh + oh-my-zsh（自动建议、语法高亮）；Claude Code 通过 `CLAUDE_CODE_SHELL` 仍用 bash |
| `ssh.nix` | SSH 服务；root 只能用密钥登录 |
| `nvidia.nix` | NVIDIA 驱动（开源内核模块）、Docker 的 GPU 支持、CUDA 13；修复了 `nvidia-smi` 启动即崩溃的问题 |
| `gpu-unlock.nix` | RTX 4090 Tensor Core 解锁，默认启用 |
| `desktop.nix` | KDE Plasma 6、登录界面、XWayland、Noto 字体、音频（采样率自适应、主板光纤输出修正、RTKit 实时优先级） |
| `input-method.nix` | Fcitx5 + RIME 雾凇拼音，作为 Wayland 输入法由 KWin 启动 |
| `storage.nix` | 挂载 NTFS 数据盘 `/mnt/data`、`/mnt/application`（内核 7.1 起的新 ntfs 驱动，出错时只读）与 SMB 共享 `/mnt/net_data`（按需自动挂载，凭据见 `/etc/nixos/smb-secrets`） |
| `power-management.nix` | 关闭睡眠和休眠；空闲 10 分钟只关显示器 |
| `dns.nix` | DNS：局域网、Headscale 和公网域名分流 |
| `gaming.nix` | Steam、DW-Proton 兼容层、ntsync |
| `waydroid.nix` | Waydroid + NVIDIA 硬件加速（`waydroid-nvidia` v0.4.0）与 Android 13 ARM 转译（`waydroid-arm-setup`，支持 `libndk` / `libhoudini`） |
| `dev-toolchains.nix` | 开发工具：gh、Rust、Python、Node、Flutter、Go、C/C++、.NET；git 设置；nix-ld（让下载来的通用 Linux 程序能直接运行） |
| `home-manager.nix` | 用户软件：QQ（`/mnt/data` 没挂载时不启动）、FlClash、Claude Code、Codex |
| `uu-remote.nix` | UU 远程被控端，以及开机自动登录 |
| `sunshine.nix` | Sunshine 游戏串流，随图形会话启动；管理页面 `https://localhost:47990`，日志 `journalctl --user -u sunshine -f` |
| `uu-accel.nix` | 网易 UU Windows 加速器（WE-Proton 内置 wintun 路由模式），运行在独立的网络命名空间 uu；提供「网易 UU 加速器」和「Steam（UU 加速）」两个独立快捷方式，游戏兼容层不受限 |
| `chaos-hdr.nix` | 把 SDR 游戏画面转成 HDR 的 KWin 特效（RTX HDR，着色器引擎作备用） |
| `browser-hdr-video.nix` | Brave 播放 HDR 视频：给 KWin 打补丁，不再截掉 Chromium 的 HDR 高光；Brave 开 NVIDIA VA-API 硬解（B 站 HEVC / HDR） |
| `flclash-tun.nix` | FlClash 代理 TUN 模式需要的特权服务 |
| `vr/steamvr.nix` | SteamVR 与 Steam Link VR：防火墙端口、vrlink 的 OpenSSL、SteamVR 仪表盘依赖；WayVR 桌面叠加层 |
| `vr/vivehub.nix` | VIVE Hub：VIVE Ultimate Tracker 的配对、建图和姿态 SDK，含 dongle 的 udev 权限规则 |
| `vr/truegear.nix` | TrueGear Player：触介体感服控制面板、BLE 后台守护进程（`truegear-daemon` 用户服务，按需启动）与效果编辑器 |
| `vr/venture.nix` | Venture：Meta Quest PC VR 模拟器（OpenXR / SteamVR），经 `steamvr-netns` 兼容 UU 网络命名空间 |
| `vr/ovrport.nix` | ovrport：Meta Quest APK 移植工具（PICO Space Pro 开源 OpenXR 分发器修复 + Linux 原生文件选择器），来自 `xkeyC/ovrport` flake |

## RTX 4090 解锁

`nixos/gpu-unlock.nix` 固定了 gpu-unlock-ada 源码及固件输入，使用当前内核编译模块，并在 initrd 的 NVIDIA 驱动加载前运行。已测试稳定，只保留启用解锁的启动项；要关闭，把 `xkeyc.gpuUnlock.enable` 设为 `false` 后重新构建。构建并安装启动项：

```bash
sudo nixos-rebuild boot --flake /home/xkeyc/Nix#xkeyc-nixos
```

改动后应完整关机再开机。屏幕可能在解锁和驱动交接时短暂变黑；如果异常，在 systemd-boot 菜单选择旧的系统代回退。

启动后检查：

```bash
journalctl -k -b | grep -i gpu_unlock
nvidia-smi
```

目标 `0000:01:00.0` 应出现 `gpu_unlock: unlocked`；还应使用同一工作负载对比解锁前后性能和结果。若日志提示固件未停止且保留 DMA 缓冲区，关机后再试，不要强制卸载模块。此路径为实验性，内核更新后需要重新构建和验证。

## 自己打包的软件

nixpkgs 里没有，或者 nixpkgs 的版本不能用的软件，在本仓库里自己打包：

| 软件 | 版本 | 用途 | 为什么自己打包 |
|---|---|---|---|
| [uu-remote-linux](https://github.com/VallierDev/uu-remote-linux) | 0.2.85 | 用官方 UU 远程客户端控制这台电脑（非官方被控端），附带一个 Linux 控制端 | nixpkgs 没有。用上游 flake 自带的打包和模块，另加补丁：KDE 下只共享一块显示器、控制端中文字体 |
| [WE-Proton](https://github.com/SHORiN-KiWATA/we-proton) | we-proton-ge11-14-37 | 带内置 wintun 与路由补丁的定制 Proton，用于运行 Windows 游戏加速器 | nixpkgs 没有；直接打包上游 release 压缩包 |
| [Chaos HDR](https://github.com/xkeyC/chaos-hdr) | 0.5.0（fork） | 用 NVIDIA TrueHDR 把 SDR 游戏转成 HDR，失败时换用着色器引擎，Alt+Z 打开控制面板 | nixpkgs 没有；上游只提供 Arch 安装脚本。fork 增加了备用引擎和更多画面选项 |
| [FlClash](https://github.com/chen08209/FlClash) | 0.9.3 | Clash Meta 代理客户端 | nixpkgs 没有 |
| [DSH Tauri](https://github.com/dsh-tauri/deepseek-harness-desktop) | 0.38.1 | DeepSeek Harness 桌面版，命令行 `dsh` 由它写进 `~/.local/bin` | nixpkgs 没有；从源码构建要 Rust + Electron + 大量 pnpm 依赖，直接用上游 deb |
| [Mister Download Manager](https://github.com/anefzaoui/misterdownloadmanager) | 0.6.1 | 纯 Rust 开源下载管理器（多线程 HTTP、视频与 BT 下载、浏览器扩展接入） | nixpkgs 没有；直接打包上游 Linux deb 并注入图形/桌面运行时库 RUNPATH |
| [VIVE Hub](https://github.com/ViveRoboticsSoftware/vivehub-linux) | 1.0.3 | VIVE Ultimate Tracker 的配对和建图工具，带姿态 SDK | nixpkgs 没有；上游只有闭源预编译包 |
| [TrueGear Player](https://truegear.cn/linuxDownload) | 1.25 | 触介体感服控制面板、BLE 守护进程与效果编辑器 | nixpkgs 没有；上游只提供闭源预编译包（.NET 单文件），放进 FHS 环境运行 |
| [Venture](https://github.com/Villagers654/Venture) | 0.3.4.1 | Meta Quest PC VR 模拟器（OpenXR） | nixpkgs 没有；直接打包上游 Linux 预编译包并注入 DT_RPATH，避免沙箱隔离 SteamVR IPC |
| [waydroid-nvidia](https://github.com/Shiro836/waydroid-nvidia) | 0.4.0 | NVIDIA 显卡硬件加速的 Waydroid（Rust `nvidia-prolapse` 驱动栈 + 配套 Android vendor 镜像） | nixpkgs 没有；社区 flake 停在 v0.2.0 不支持 620+ 驱动，这里打包上游 v0.4.0 并配离线 ARM 转译工具 `waydroid-arm-setup` |

打包文件在 `nixos/packages/` 和 `nixos/vr/packages/`。以前存档的 ALVR、Monado、WiVRn 配置已删除，需要时从提交 `4f5a0fb` 找回。

另外有两份外部源码直接从 GitHub 引用（定义在 `flake.nix`，锁定到固定提交）：

| 名字 | 是什么 |
|---|---|
| `home-manager` | Home Manager 本身 |
| `chaos-hdr` | [Chaos HDR fork](https://github.com/xkeyC/chaos-hdr) 的源码、打包和 NixOS 模块 |

## 日常维护

### 应用配置改动

```sh
sudo nixos-rebuild switch
```

`/etc/nixos/flake.nix` 是指向本仓库的软链接，所以不用写路径。也可以显式指定：
`sudo nixos-rebuild switch --flake ~/Nix#xkeyc-nixos`。

只想先试着构建、不切换系统：

```sh
nixos-rebuild build --flake .#xkeyc-nixos
nix store diff-closures /run/current-system ./result   # 列出将要变化的软件版本
```

> **新建文件要先 `git add`。** 本仓库是 git 仓库，构建时 Nix 只能看到 git 跟踪的文件。
> 新建的 `.nix` 文件不 `git add`（不需要提交）就会报 `path ... does not exist`。


### 隐私配置（private/）

不想公开的内容（用户初始密码的哈希、git 邮箱、磁盘 UUID）放在 `private/default.nix`。
这个目录不进 git，构建时通过 `flake.nix` 里的 `private` 输入单独读取。

- **改完 `private/` 一定要执行 `nix flake update private`**，否则构建会报哈希不匹配。
  这是因为 Nix 把它当作外部依赖，`flake.lock` 里记录了它的哈希。
- 在新机器上：`cp -r private.example private`，按注释填入真实值，再执行 `nix flake update private`。
  密码哈希用 `mkpasswd -m sha-512` 生成；它只在第一次创建用户时生效，之后改密码用 `passwd`。
  磁盘 UUID 用 `lsblk -f` 查看。
- 如果重新运行 `nixos-generate-config` 生成 `hardware-configuration.nix`，新文件里会带回
  `device = "/dev/disk/by-uuid/..."`：把这些行删掉，UUID 改填到 `private/default.nix`。

### 升级软件

```sh
nix flake update nixpkgs     # 升级系统软件
sudo nixos-rebuild switch
```

`flake.nix` 里的外部源码都在 url 中写死了提交号，`nix flake update` 不会让它们变化。
要升级时，先把 url 里的提交号改成新的，再执行 `nix flake update <名字>`。

升级 nixpkgs 时要同时升级 home-manager，否则可能出现选项不匹配的报错。

自己打包的软件，修改 `version` 或 `rev`，把 `hash`（Rust 软件还有 `cargoHash`）改成 `lib.fakeHash`，
构建一次，再从报错里复制正确的哈希填回去。uu-remote-linux 是 flake 输入，改 `flake.nix` 里的提交号后执行
`nix flake update uu-remote-linux`；`nixos/packages/uu-remote-linux-*.patch` 打不上时按上游新代码重新制作。

### 清理磁盘

```sh
sudo nix-collect-garbage --delete-older-than 14d
```

清理后，外部源码（GitHub 上的提交）下次构建时可能要重新下载，但都不大。

## 注意事项

### 开机自动登录后，KDE 钱包需要手动解锁

为了让 UU 远程开机后就能连上，系统会自动登录 xkeyc，然后立刻锁屏（远程连上后，用客户端的
「自动解锁被控端」进入桌面）。

正常手动登录时，系统会用你输入的登录密码顺带解锁 KDE 钱包；自动登录不需要输入密码，
钱包就保持锁定。gh 的 GitHub 令牌存在钱包里，所以：

- 开机后第一次 `git push`、`git pull` 或使用 `gh` 时，会弹出 KDE 钱包窗口，输入登录密码即可。
  远程控制时这个窗口也会出现，在远程画面里输入就行。
- 不想每次输入，可以让 gh 把令牌存成文件：
  `gh auth logout && gh auth login -h github.com -p https -w --insecure-storage`。
  令牌会以明文写入 `~/.config/gh/hosts.yml`（只有你能读）。

### UU 远程锁屏时是黑屏、不能操作

这是程序有意为之：本机锁屏时，被控端不传画面，也不接受键盘鼠标。
在官方客户端里打开这台电脑的 **「自动解锁被控端」**，填入 xkeyc 的登录密码，
以后连上锁屏状态的电脑时，它会自动解锁。

### UU 远程只显示一块显示器

KDE 的远程桌面接口不提供选择屏幕的窗口，有多块显示器时，会把所有屏幕拼成一整张画面。
本配置给程序打了补丁，改为只共享其中一块，由 `nixos/uu-remote.nix` 中的
`UU_PORTAL_MONITOR` 指定（默认 `"0"`，一般是主显示器）。

换成另一块显示器：

1. 把 `UU_PORTAL_MONITOR` 改成 `"1"`，执行 `sudo nixos-rebuild switch`；
2. 执行 `systemctl --user restart uuremote-native`，重新连接。

不确定哪个序号对应哪块屏幕时，连接一次后运行
`journalctl --user -u uuremote-native | grep 'Portal monitor stream'`，
每行会列出一块屏幕的位置和尺寸，正在显示的那块标有 `(selected)`。
删掉 `UU_PORTAL_MONITOR` 这一行，就恢复为共享整个桌面。
