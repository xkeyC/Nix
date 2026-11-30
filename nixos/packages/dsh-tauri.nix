# DSH Tauri：DeepSeek Harness 的桌面版（https://github.com/dsh-tauri/deepseek-harness-desktop）。
#
# 从源码构建要 Rust + Electron + 一大堆 pnpm 依赖，这里直接用上游发布的 x64 .deb。
# deb 里是 Tauri 主程序 /usr/bin/deepseek-harness-desktop、随包 Electron（/usr/lib/DSH Tauri/runtime）
# 和资源目录；Tauri 按 /usr/bin → /usr/lib/<productName> 找资源，所以原样放进 FHS 环境运行，
# 与上游 Copr 包的布局一致。
#
# Harness 内核（dsh）、pnpm 和插件都由应用自己下载到数据目录（~/.local/share/dsh-tauri 等），
# 不走 Nix；插件里的原生 .node 模块是预编译的 glibc 二进制，FHS 环境正好能跑。
#
# 命令行集成：应用会把 dsh/pnpm 的 shim 写到 ~/.local/bin，PATH 里没有这个目录时还会
# 往 ~/.zshrc / ~/.bashrc 追加导出块。这两个文件是 Home Manager 的符号链接，被它
# rename 覆盖后下次激活会冲突，所以启动前先把 ~/.local/bin 放进 PATH，让它跳过改 rc。
#
# 应用内更新：NixOS 上识别不出 deb/rpm，会下载 AppImage 直接执行，绕过 Nix。上游只有编译期的
# DSH_DISTRO_MANAGED 能关掉更新，没有运行时开关；所以每次启动前把设置文件（普通 JSON）里的
# 「自动更新」改回 false，只留手动「检查更新」。升级改这里的 version/hash。
{ lib
, stdenvNoCC
, fetchurl
, dpkg
, buildFHSEnv
, appimageTools
, zenity
, writeShellScript
, jq
, patchelf
, alsa-lib
, at-spi2-core
, cairo
, cups
, dbus
, expat
, glib
, gtk3
, libgbm
, libx11
, libxcb
, libxcomposite
, libxdamage
, libxext
, libxfixes
, libxkbcommon
, libxrandr
, nspr
, nss
, pango
, systemdMinimal
}:

let
  pname = "dsh-tauri";
  version = "0.34.1";

  unwrapped = stdenvNoCC.mkDerivation {
    pname = "${pname}-unwrapped";
    inherit version;

    src = fetchurl {
      url = "https://github.com/dsh-tauri/deepseek-harness-desktop/releases/download/v${version}/Deepseek.Harness.Desktop_${version}_amd64.deb";
      hash = "sha256-Me50qvoA4rHsPuuHwQt4jsS3ulHfkZJH15XDXaLYL8U=";
    };

    nativeBuildInputs = [ dpkg patchelf ];
    dontConfigure = true;
    dontBuild = true;
    # 二进制在 FHS 环境里跑，fixup 不动 ELF；只在下面手工给 Electron 加 RUNPATH。
    dontPatchELF = true;
    dontStrip = true;

    unpackPhase = "dpkg-deb -x $src .";
    # ~/.local/bin/dsh 是应用生成的 shim，在 FHS 环境外直接用随包 Electron 当 node 跑。
    # 解释器保持 /lib64/ld-linux-x86-64.so.2（FHS 里是环境自带的 glibc，外面是 nix-ld），
    # 只追加它链接的库的 RUNPATH，这样 FHS 外也能加载；FHS 里 GPU 驱动等 dlopen 照旧。
    installPhase = ''
      mkdir -p $out
      cp -a usr/. $out/
      patchelf --add-rpath ${lib.makeLibraryPath [
        alsa-lib at-spi2-core cairo cups dbus expat glib gtk3 libgbm libx11 libxcb
        libxcomposite libxdamage libxext libxfixes libxkbcommon libxrandr nspr nss pango systemdMinimal
      ]} "$out/lib/DSH Tauri/runtime/linux-x64/DSH Tauri"
    '';
  };

  fhs = buildFHSEnv (appimageTools.defaultFhsEnvArgs // {
    pname = "${pname}-fhs";
    inherit version;
    # unwrapped 提供 /usr/bin 与 /usr/lib/DSH Tauri；zenity 是 deb 的依赖，原生对话框用。
    targetPkgs = pkgs: appimageTools.defaultFhsEnvArgs.targetPkgs pkgs ++ [
      unwrapped
      zenity
      pkgs.libayatana-appindicator # 托盘图标（tray-icon 运行时 dlopen，缺了直接 panic）
    ];
    runScript = writeShellScript "${pname}-run" ''
      case ":$PATH:" in
        *":$HOME/.local/bin:"*) ;;
        *) export PATH="$HOME/.local/bin:$PATH" ;;
      esac
      store="''${XDG_DATA_HOME:-$HOME/.local/share}/dsh-tauri/.store.dat"
      if [ -f "$store" ] && ${jq}/bin/jq -e '.setting.auto_update != false' "$store" >/dev/null 2>&1; then
        ${jq}/bin/jq '.setting.auto_update = false' "$store" > "$store.tmp" && mv "$store.tmp" "$store" || rm -f "$store.tmp"
      fi
      exec /usr/bin/deepseek-harness-desktop "$@"
    '';
  });
in
stdenvNoCC.mkDerivation {
  inherit pname version;
  dontUnpack = true;

  installPhase = ''
    mkdir -p $out/bin $out/share
    ln -s ${fhs}/bin/${pname}-fhs $out/bin/${pname}
    cp -r ${unwrapped}/share/icons $out/share/
    install -Dm644 "${unwrapped}/share/applications/DSH Tauri.desktop" $out/share/applications/dsh-tauri.desktop
    substituteInPlace $out/share/applications/dsh-tauri.desktop \
      --replace-fail 'Exec=deepseek-harness-desktop' "Exec=$out/bin/${pname} %u"
  '';

  passthru = { inherit unwrapped fhs; };

  meta = {
    description = "Desktop application for DeepSeek Harness (dsh)";
    homepage = "https://github.com/dsh-tauri/deepseek-harness-desktop";
    license = lib.licenses.mit;
    platforms = [ "x86_64-linux" ];
    mainProgram = pname;
  };
}
