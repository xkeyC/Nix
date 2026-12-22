{ config, pkgs, inputs, ... }:

let
  dwproton = pkgs.writeShellScriptBin "dwproton" ''
    if [ "$#" -eq 0 ] || [ "$1" = "--help" ]; then
      echo '用法: dwproton [run|runinprefix|waitforexitandrun] <程序.exe> [参数...]'
      echo '      dwproton <程序.exe> [参数...]'
      echo '默认兼容目录: ~/.local/share/dwproton/default；可通过 STEAM_COMPAT_DATA_PATH 覆盖。'
      exit 0
    fi

    export STEAM_COMPAT_CLIENT_INSTALL_PATH="''${STEAM_COMPAT_CLIENT_INSTALL_PATH:-$HOME/.local/share/Steam}"
    export STEAM_COMPAT_DATA_PATH="''${STEAM_COMPAT_DATA_PATH:-''${XDG_DATA_HOME:-$HOME/.local/share}/dwproton/default}"
    mkdir -p "$STEAM_COMPAT_DATA_PATH"

    case "$1" in
      run|runinprefix|waitforexitandrun|getcompatpath|getnativepath|destroyprefix) ;;
      *) set -- run "$@" ;;
    esac
    exec ${config.programs.steam.package.run}/bin/steam-run \
      ${pkgs.dwproton-bin.steamcompattool}/proton "$@"
  '';
  dwprotonExplorer = pkgs.runCommand "dwproton-explorer" { } ''
    mkdir -p "$out/bin"
    ln -s ${pkgs.dwproton-bin.steamcompattool}/files/lib/wine/x86_64-windows/explorer.exe "$out/bin/dwproton-explorer.exe"
  '';
  rsiLauncher = pkgs.symlinkJoin {
    name = "rsi-launcher-disable-gpu";
    paths = [ inputs.nix-citizen.packages.${pkgs.stdenv.hostPlatform.system}.rsi-launcher ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram "$out/bin/rsi-launcher" --append-flags "--disable-gpu"
    '';
  };
  # 在 uu 网络命名空间里启动 RSI Launcher，供联机游玩时吃 UU 加速器路由；
  # 原「RSI Launcher」留在宿主网络，方便更新大文件时走宿主代理（mcdn）。
  rsiLauncherUu = pkgs.writeShellApplication {
    name = "rsi-launcher-uu";
    runtimeInputs = with pkgs; [ coreutils iproute2 libnotify ];
    text = ''
      fail() {
        echo "rsi-launcher-uu: $1" >&2
        notify-send -a rsi-launcher-uu -i rsi-launcher "RSI Launcher（UU 加速）" "$1" || true
        exit 1
      }

      [ -e /run/netns/uu ] || fail "网络命名空间 uu 不存在，见 systemctl status uu-netns。"
      for _ in $(seq 15); do
        [ -n "$(/run/wrappers/bin/uu-netns ip -4 route show default)" ] && break
        sleep 1
      done
      [ -n "$(/run/wrappers/bin/uu-netns ip -4 route show default)" ] || fail "uu 空间没拿到 IP，见 journalctl -u uu-netns-dhcp。"

      # 跳过宿主 KDE kioslaverc 的 127.0.0.1:7890 代理。
      export auto_proxy="" AUTO_PROXY=""
      export http_proxy="" https_proxy="" all_proxy=""
      export HTTP_PROXY="" HTTPS_PROXY="" ALL_PROXY=""
      export no_proxy="*" NO_PROXY="*"

      exec /run/wrappers/bin/uu-netns ${rsiLauncher}/bin/rsi-launcher "$@"
    '';
  };
  # 内核把 core 通过管道交给它；Wine 进程直接丢弃，其余照常转给 systemd-coredump。
  # 第一个参数是 %P（全局 PID），崩溃进程在管道读完前不会被回收，/proc/PID/exe 还在。
  # Wine 进程的 exe 是 wine64-preloader / wine（comm 才是 .exe 名），容器里路径可能不同，按文件名和 lib/wine 匹配。
  coredumpFilter = pkgs.writeShellScript "coredump-filter" ''
    exe=$(${pkgs.coreutils}/bin/readlink "/proc/$1/exe" 2>/dev/null)
    name=''${exe##*/}
    case "$name" in wine*) exit 0 ;; esac
    case "$exe" in */lib/wine/*) exit 0 ;; esac
    exec ${config.systemd.package}/lib/systemd/systemd-coredump "$@"
  '';
in
{
  nixpkgs.overlays = [
    # DWProton 用官方仓库（dawn.wine/dawn-winery/dwproton）的最新 release，不等 nixpkgs。
    # 升级：改 version 和 hash（nix-prefetch-url --unpack --name source <url>）。
    (final: prev:
      let
        version = "dwproton-11.0-20";
      in {
        dwproton-bin = prev.dwproton-bin.overrideAttrs (old: {
          inherit version;
          src = final.fetchzip {
            url = "https://dawn.wine/dawn-winery/dwproton/releases/download/${version}/${version}-x86_64.tar.xz";
            hash = "sha256-1sQ7ryXJ+7YfltXP+0KNEINiMYvI58O9V2sQHm2JLwg=";
          };
          toolName = "${version}-x86_64";
        });
      })
    # nixpkgs 还停在 GE-Proton11-17，这里先升到 11-19；nixpkgs 赶上后删掉。
    (final: prev:
      let
        version = "GE-Proton11-19";
      in {
        proton-ge-bin = prev.proton-ge-bin.overrideAttrs (old: {
          inherit version;
          src = final.fetchzip {
            url = "https://github.com/GloriousEggroll/proton-ge-custom/releases/download/${version}/${version}-x86_64.tar.gz";
            hash = "sha256-Q4C1QvTd1Smnn4cisDpKZkmldcCVGdcdCBLLwsbTXr0=";
          };
          toolName = "${version}-x86_64";
        });
      })
  ];

  environment.systemPackages = [
    dwproton
    dwprotonExplorer
    rsiLauncher
    rsiLauncherUu
    (pkgs.makeDesktopItem {
      name = "rsi-launcher-uu";
      desktopName = "RSI Launcher（UU 加速）";
      comment = "在独立网络命名空间 uu 里运行 RSI Launcher，共享 UU 加速器路由";
      exec = "rsi-launcher-uu %U";
      icon = "rsi-launcher";
      categories = [ "Game" ];
    })
  ];

  # Steam 的着色器预缓存是关着的（不下载也不上传），NVIDIA 驱动缓存于是落在 ~/.cache/nvidia。
  # 驱动按 /proc/self/exe 给缓存文件命名，Wine 下所有进程都是同一个 wine64-preloader，
  # 启动器、explorer.exe、xalia 也在用 Vulkan，每个进程锁一个文件；游戏常常拿不到自己攒下的那份，每次都重新编译。
  # 这里用 NVIDIA 应用配置文件按 comm（Wine 下即 exe 名，最长 15 字符）给游戏单独的缓存目录。
  # 驱动不会自己创建这个目录，所以由 tmpfiles 建。
  home-manager.sharedModules = [
    ({ config, lib, ... }:
      let
        perGameShaderCache = {
          "Endfield.exe" = "endfield";
        };
        cacheDir = name: "${config.xdg.cacheHome}/nvidia-games/${name}";
      in
      {
        home.file.".nv/nvidia-application-profiles-rc.d/per-game-shader-cache.json".text = builtins.toJSON {
          rules = lib.mapAttrsToList (comm: name: {
            pattern = { feature = "commname"; matches = comm; };
            profile = "shader-cache-${name}";
          }) perGameShaderCache;
          profiles = lib.mapAttrsToList (_: name: {
            name = "shader-cache-${name}";
            settings = [ { key = "GLShaderDiskCachePath"; value = cacheDir name; } ];
          }) perGameShaderCache;
        };
        systemd.user.tmpfiles.rules = map (name: "d ${cacheDir name} 0700 - - -") (lib.attrValues perGameShaderCache);
      })
  ];
  # Steam 模块同时启用 32 位图形库，供 Steam 和 Windows 游戏使用。
  programs.steam = {
    enable = true;
    extraCompatPackages = [ pkgs.dwproton-bin pkgs.proton-ge-bin ];
  };

  # ntsync 是内核里的 NT 同步原语驱动，行为比 fsync 更接近 Windows。内核把它编译成了模块，但默认
  # 不加载；加载后会出现 /dev/ntsync（权限由内核设为 0666），DW-Proton 的 wineserver 检测到后会自动使用
  # （日志里会出现 “ntsync: up and running.”，设置 PROTON_NO_NTSYNC=1 可以关闭）。
  boot.kernelModules = [ "ntsync" ];

  # Wine/Proton 游戏退出时经常段错误（鸣潮每次退出都崩），每次几十 MB 的 core 加一条带栈回溯的日志，
  # 还会弹 DrKonqi 通知。这里只关 Wine 的 coredump，其他程序不受影响。
  # 60-nixos.conf 在 systemd 的 50-coredump.conf 之后加载，所以这里的 core_pattern 生效；
  # 内核限制 core_pattern 最长 128 字节，参数与 systemd 的保持一致。
  boot.kernel.sysctl."kernel.core_pattern" = "|${coredumpFilter} %P %u %g %s %t %c %h %d %F %I";
}
