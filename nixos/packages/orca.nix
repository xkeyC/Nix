# Orca：并行跑多个编码 Agent（Claude Code、Codex 等）的 IDE（https://github.com/stablyai/orca）。
#
# 源码构建要 pnpm + Electron + 一堆原生模块，这里直接用上游发布的 x64 .deb（/opt/Orca，随包 Electron）。
# 不放进 FHS 环境：应用里的终端要跑用户自己的 shell 和工具，bwrap 里 sudo 等会失效。
# 改成 autoPatchelf 修补随包 Electron、辅助程序和 node_modules 里的原生模块，
# 运行时 dlopen 的库（libGL、libsecret、pipewire 等，参照 nixpkgs 的 electron-bin）写进 RUNPATH。
# resources/orcad-template 是部署到远程主机的运行时（含 musl/arm64 版本），原样保留不修补。
#
# 命令：orca-ide 是上游的 CLI（等同 deb 安装到 /usr/bin 的符号链接），图形界面从菜单项启动。
# 不叫 orca：系统里已有同名的 GNOME 屏幕阅读器。
#
# 应用内更新：electron-updater 按 resources/package-type 选更新方式，deb 会走 pkexec dpkg。
# 删掉这个标记后退回 AppImage 更新器，没有 APPIMAGE 环境变量就不启用。升级改这里的 version/hash。
#
# 缩放：KDE Wayland 下 Electron 把显示器缩放（2）和 GTK 的 gtk-xft-dpi（KDE 按缩放写成 192）各算一次，
# devicePixelRatio 成了 4，界面大一倍。Wayland 下加 --force-device-scale-factor=1 去掉多出来的那份，
# 显示器缩放照常生效。菜单项走 orca-ide-desktop；`orca-ide open` 由 CLI 拉起应用，参数从 ORCA_ELECTRON_ARGS 读。
#
# 未带上 deb 依赖里电脑操控（computer use）功能用的 python3-gi、xdotool、xclip、xvfb。
{ lib
, stdenv
, fetchurl
, dpkg
, autoPatchelfHook
, makeWrapper
, alsa-lib
, at-spi2-atk
, at-spi2-core
, cairo
, cups
, dbus
, expat
, gdk-pixbuf
, glib
, gtk3
, libdrm
, libgbm
, libGL
, libnotify
, libpulseaudio
, libsecret
, libx11
, libxcb
, libxcomposite
, libxdamage
, libxext
, libxfixes
, libxkbcommon
, libxkbfile
, libxrandr
, libxshmfence
, nspr
, nss
, pango
, pipewire
, systemd
, vulkan-loader
}:

stdenv.mkDerivation (finalAttrs: {
  pname = "orca-ide";
  version = "1.4.314";

  src = fetchurl {
    url = "https://github.com/stablyai/orca/releases/download/v${finalAttrs.version}/orca-ide_${finalAttrs.version}_amd64.deb";
    hash = "sha256-bA5Bzg2h32RLNv4YqpQs/sLdSlLZTRg0sgyTQA9UDzI=";
  };

  nativeBuildInputs = [ dpkg autoPatchelfHook makeWrapper ];

  buildInputs = [
    alsa-lib at-spi2-atk at-spi2-core cairo cups dbus expat gdk-pixbuf glib gtk3 libdrm libgbm
    libx11 libxcb libxcomposite libxdamage libxext libxfixes libxkbcommon libxkbfile libxrandr
    libxshmfence nspr nss pango stdenv.cc.cc systemd vulkan-loader
  ];

  # Electron 运行时 dlopen，不在 NEEDED 里。
  runtimeDependencies = [ libGL libnotify libpulseaudio libsecret pipewire systemd vulkan-loader ];

  unpackPhase = "dpkg-deb -x $src .";

  dontConfigure = true;
  dontBuild = true;
  dontStrip = true;
  # 只修补下面挑出来的文件，orcad-template 里的远程运行时不能动。
  dontAutoPatchelf = true;

  installPhase = ''
    runHook preInstall

    mkdir -p $out/opt $out/bin $out/share
    cp -a opt/Orca $out/opt/
    cp -a usr/share/icons $out/share/

    rm $out/opt/Orca/resources/package-type
    # 换成 nixpkgs 的 vulkan-loader，才能找到 /run/opengl-driver 下的 ICD。
    rm $out/opt/Orca/libvulkan.so.1
    ln -s ${lib.getLib vulkan-loader}/lib/libvulkan.so.1 $out/opt/Orca/libvulkan.so.1

    # CLI 脚本按自身真实路径找到 /opt/Orca（deb 的 postinst 也是做符号链接），包一层只为加缩放参数。
    makeWrapper $out/opt/Orca/resources/bin/orca-ide $out/bin/orca-ide \
      --run 'if [ -n "''${WAYLAND_DISPLAY:-}" ]; then export ORCA_ELECTRON_ARGS="''${ORCA_ELECTRON_ARGS:+$ORCA_ELECTRON_ARGS }--force-device-scale-factor=1"; fi'
    makeWrapper $out/opt/Orca/orca-ide $out/bin/orca-ide-desktop \
      --run 'if [ -n "''${WAYLAND_DISPLAY:-}" ]; then set -- --force-device-scale-factor=1 "$@"; fi'

    install -Dm644 usr/share/applications/orca-ide.desktop $out/share/applications/orca-ide.desktop
    substituteInPlace $out/share/applications/orca-ide.desktop \
      --replace-fail 'Exec=/opt/Orca/orca-ide' "Exec=$out/bin/orca-ide-desktop"

    runHook postInstall
  '';

  postFixup = ''
    files=()
    while IFS= read -r -d "" f; do
      isELF "$f" && files+=("$f")
    done < <(find $out/opt/Orca \
      \( -path '*/resources/orcad-template' -o -name musl_x64 -o -name linux-arm64 \) -prune \
      -o -type f -print0)
    autoPatchelf "''${files[@]}"
  '';

  meta = {
    description = "IDE for running parallel coding agents";
    homepage = "https://github.com/stablyai/orca";
    license = lib.licenses.mit;
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    mainProgram = "orca-ide";
  };
})
