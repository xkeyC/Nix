# Home Manager 相关：用户级软件包与激活行为。
#
#   * Linux QQ（NT 版，Electron；非自由软件，allowUnfree 已在
#     nix-settings.nix 开启）；/mnt/data 没挂载时不启动
#   * FlClash（ClashMeta 代理客户端，打包见 packages/flclash.nix）
#   * Claude Code CLI（命令 claude；官方二进制打包）
#   * Codex CLI（命令 codex；Rust 实现）
#   * Antigravity CLI（命令 agy；官方二进制，打包来自 antigravity-nix flake）
#   * DSH Tauri（DeepSeek Harness 桌面版，上游 deb；打包见 packages/dsh-tauri.nix）
#   * Orca（并行跑编码 Agent 的 IDE，上游 deb；打包见 packages/orca.nix，命令 orca-ide）
#   * Mister Download Manager（Rust 开源下载管理器，上游 deb；打包见 packages/misterdownloadmanager.nix）
#
# 都放在用户 profile 里（/etc/profiles/per-user/xkeyc/bin），不放进系统包集合。
{ config, lib, pkgs, inputs, ... }:

let
  flclash = pkgs.callPackage ./packages/flclash.nix { };
  dsh-tauri = pkgs.callPackage ./packages/dsh-tauri.nix { };
  orca-ide = pkgs.callPackage ./packages/orca.nix { };
  misterdownloadmanager = pkgs.callPackage ./packages/misterdownloadmanager.nix { };

  # codex 用 nixos-unstable 的版本（有 binary cache），不取 master 的新版本本地编译。
  codex = pkgs.codex;

  # claude-code 是官方二进制，取 nixpkgs-claude-code（master）和 nixos-unstable 里较新的那个，
  # 依赖仍来自系统的 nixpkgs。unstable 追上后自动回到 unstable 的版本。
  masterClaudeCode = pkgs.callPackage "${inputs.nixpkgs-claude-code}/pkgs/by-name/cl/claude-code/package.nix" { };
  claude-code =
    if lib.versionOlder pkgs.claude-code.version masterClaudeCode.version
    then masterClaudeCode else pkgs.claude-code;

  # QQ 的聊天记录在 /mnt/data 上（~/.config/QQ 里的 nt_qq_*、global 是指过去的符号链接）。
  # 如果在盘没有挂载时启动，QQ 会把目录创建在根分区的空挂载点里，挂载后这些目录被覆盖，聊天记录看起来就“丢失”了。
  # 修复包使用系统的 nixpkgs 和 QQ，避免引入另一套运行时依赖。
  qqFix = (inputs.linuxqq-wayland-fix.overlays.default pkgs pkgs).linuxqq-wayland-fix;
  # 命令和菜单项都先检查挂载：登录时会话恢复启动 QQ 可能比挂载更早，最多先等 10 秒。
  qq = pkgs.symlinkJoin {
    name = "qq-${pkgs.qq.version}";
    paths = [ pkgs.qq qqFix ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      rm $out/bin/qq $out/bin/linuxqq-wayland-fix $out/share/applications/qq.desktop $out/share/applications/linuxqq-wayland-fix.desktop
      makeWrapper ${qqFix}/bin/linuxqq-wayland-fix $out/bin/linuxqq-wayland-fix --run '
        case "''${1:-}" in --doctor|--version|-h|--help|install|uninstall) ;; *)
        for _ in $(seq 20); do ${pkgs.util-linux}/bin/mountpoint -q /mnt/data && break; sleep 0.5; done
        if ! ${pkgs.util-linux}/bin/mountpoint -q /mnt/data; then
          ${pkgs.libnotify}/bin/notify-send -a QQ -i dialog-warning "QQ 没有启动" "/mnt/data 没有挂载，聊天记录在那块盘上" || true
          exit 1
        fi ;;
        esac'
      ln -s $out/bin/linuxqq-wayland-fix $out/bin/qq
      sed "s|${qqFix}/bin/linuxqq-wayland-fix|$out/bin/linuxqq-wayland-fix|" ${qqFix}/share/applications/linuxqq-wayland-fix.desktop > $out/share/applications/qq.desktop
    '';
  };
in
{
  # 用户环境声明在 home/xkeyc.nix。
  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    extraSpecialArgs = { inherit inputs; };
    users.xkeyc = import ../home/xkeyc.nix;
  };

  # 遇到已有的非符号链接文件（例如残留的 10-hm-fonts.conf）时，
  # 自动改名为 *.hm-backup，防止整个 Home Manager 激活失败。
  home-manager.backupFileExtension = "hm-backup";

  home-manager.sharedModules = [
    {
      home.packages = [
        qq
        flclash
        claude-code
        codex
        inputs.antigravity-nix.packages.${pkgs.stdenv.hostPlatform.system}.google-antigravity-cli
        dsh-tauri
        orca-ide
        misterdownloadmanager
      ];
    }
  ];
}
