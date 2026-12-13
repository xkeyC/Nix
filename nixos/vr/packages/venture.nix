# Venture：Meta Quest PC VR 模拟器（在 PC 头显上通过 OpenXR 原生运行 Quest 游戏）。
#
# 上游 https://github.com/Villagers654/Venture 发布预编译 Linux 压缩包（静态链接 libc++，自带
# ANGLE、FFmpeg、SQLite 与精简 JRE；仅依赖宿主 glibc、Vulkan loader、桌面会话与 OpenXR 运行时）。
# 当前固定到 v0.3.0-rc.2.1（0.3.0 候选版），相比 0.2.5.1 修复了本机 Linux SteamVR 关键问题：
#   * Linux SteamVR + NVIDIA 620.xx 时钟漂移导致的持续重投影抖动（#223）；
#   * PICO 头显在 SteamVR 上无法启动、SteamVR 黑屏与手柄/手追冲突；
#   * 非 Steam Frame 设备不再申请高优先级 GPU 队列，避免 SteamVR 启动重试卡住；
#   * 内置 `venture-runtime --host-check` 主机兼容性检查与 Android 2D（layoutlib 按需下载）。
#
# 打包方式：不放进 bwrap/FHS 沙箱，直接保留上游 /opt/venture 布局并用 patchelf 注入 DT_RPATH：
#   * 不进沙箱可直接看到宿主 `/proc`（Add games to Steam 检测运行中的 steam 与 systemd-run），
#     并直接共享宿主的 `/dev/shm`、SysV IPC 与 SteamVR `vrclient.so`，无需额外容器映射。
#   * Venture 注册临时 `oculus://` 登录回调与写入 Steam 非 Steam 快捷方式时使用 `/proc/self/exe`
#     （直接执行 `$out/opt/venture/venture` 而绕过包装脚本）。写入 DT_RPATH（`--force-rpath`）后：
#       - 直接执行 ELF 也能找到 Wayland / Vulkan / libsecret / 音频等运行时 dlopen 的库；
#       - `venture-runtime` dlopen SteamVR 的 `vrclient.so` 时，glibc 会顺着 DT_RPATH 解析
#         `vrclient.so` 依赖的 `libGL.so.1`、`libEGL.so.1`、`libuuid.so.1`；
#       - 从 Steam 快捷方式启动时，DT_RPATH 优先级高于 Steam Runtime 的 LD_LIBRARY_PATH，
#         不会被 Steam 旧库劫持；`$ORIGIN` 排在最前（且 ANGLE 按完整路径加载），不与 libglvnd 冲突。
#   * `$out/bin/venture` 与 `$out/bin/venture-runtime` 经 `steamvr-netns` 启动：Steam 走「Steam（UU 加速）」
#     时自动进入网络命名空间 uu 连接 `vrserver` 的抽象套接字；正常启动的 Steam 留在宿主网络（走 FlClash）。
#     若 Steam 在 uu 空间运行且需要在 Venture 内走宿主代理登录 Meta 或下载游戏，可用
#     `VENTURE_HOST_NET=1 venture` 跳过命名空间切换。
#   * `/nix/store` 只读，上游自更新器检测到目录不可写后自动切到仅提示网页下载，不会尝试就地覆盖。
#   * 数据与日志位于 `~/.local/share/venture/`。
{ lib
, stdenv
, fetchurl
, patchelf
, makeWrapper
, runtimeShell
, steamvrNetns ? null
, alsa-lib
, android-tools
, dbus
, fontconfig
, freetype
, glib
, gtk3
, icu
, libayatana-appindicator
, libdrm
, libgbm
, libglvnd
, libpulseaudio
, libsecret
, libx11
, libxcb
, libxcursor
, libxext
, libxfixes
, libxi
, libxkbcommon
, libxrandr
, libxscrnsaver
, pipewire
, systemd
, util-linux
, vulkan-loader
, wayland
, xdg-utils
, zlib
}:

let
  pname = "venture";
  version = "0.3.0-rc.2.1";
  archiveVersion = "0.3.0";

  runtimeLibs = [
    stdenv.cc.cc.lib
    vulkan-loader
    libglvnd
    util-linux.lib
    wayland
    libxkbcommon
    libx11
    libxcb
    libxext
    libxcursor
    libxfixes
    libxi
    libxrandr
    libxscrnsaver
    pipewire
    libpulseaudio
    alsa-lib
    dbus
    libsecret
    fontconfig
    freetype
    libdrm
    libgbm
    gtk3
    glib
    libayatana-appindicator
    systemd
    zlib
    icu
  ];

  rpath = "$ORIGIN:/run/opengl-driver/lib:${lib.makeLibraryPath runtimeLibs}";
  libRpath = "$ORIGIN:${lib.makeLibraryPath [ stdenv.cc.cc.lib vulkan-loader libglvnd ]}";
  runtimeBinPath = lib.makeBinPath [ android-tools xdg-utils systemd ];
in
stdenv.mkDerivation {
  inherit pname version;

  src = fetchurl {
    url = "https://github.com/Villagers654/Venture/releases/download/v${version}/Venture-${archiveVersion}-linux-x86_64.tar.gz";
    hash = "sha256-lobac2QCk/SJDEW+Y/G2abMXDG4adOYB0uvHr1G7qQk=";
  };

  nativeBuildInputs = [ patchelf makeWrapper ];

  dontConfigure = true;
  dontBuild = true;
  dontStrip = true;
  # 只给需要定位系统库的主程序和随包原生库打精确 RPATH，避免 autoPatchelf 修改内部 JRE 布局。
  dontPatchELF = true;

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/opt/venture" "$out/bin" "$out/share"
    cp -a share/. "$out/share/"
    find . -mindepth 1 -maxdepth 1 ! -name share -exec cp -a {} "$out/opt/venture/" \;

    interp="${stdenv.cc.bintools.dynamicLinker}"

    for bin in "$out/opt/venture/venture" "$out/opt/venture/venture-runtime"; do
      patchelf --set-interpreter "$interp" --force-rpath --set-rpath '${rpath}' "$bin"
    done

    for so in "$out"/opt/venture/lib*.so*; do
      [ -f "$so" ] || continue
      patchelf --force-rpath --set-rpath '${libRpath}' "$so"
    done

    for jbin in \
      "$out/opt/venture/java/jdk/bin/java" \
      "$out/opt/venture/java/jdk/bin/keytool" \
      "$out/opt/venture/java/jdk/lib/jexec" \
      "$out/opt/venture/java/jdk/lib/jspawnhelper"; do
      [ -f "$jbin" ] || continue
      patchelf --set-interpreter "$interp" "$jbin"
    done

    cat > "$out/bin/venture" <<EOF
    #!${runtimeShell}
    export PATH="${runtimeBinPath}\''${PATH:+:\$PATH}"
    ${lib.optionalString (steamvrNetns != null) ''
    if [ -z "\''${VENTURE_HOST_NET:-}" ]; then
      exec ${steamvrNetns}/bin/steamvr-netns "$out/opt/venture/venture" "\$@"
    fi
    ''}exec "$out/opt/venture/venture" "\$@"
    EOF

    cat > "$out/bin/venture-runtime" <<EOF
    #!${runtimeShell}
    export PATH="${runtimeBinPath}\''${PATH:+:\$PATH}"
    ${lib.optionalString (steamvrNetns != null) ''
    if [ -z "\''${VENTURE_HOST_NET:-}" ]; then
      exec ${steamvrNetns}/bin/steamvr-netns "$out/opt/venture/venture-runtime" "\$@"
    fi
    ''}exec "$out/opt/venture/venture-runtime" "\$@"
    EOF

    chmod +x "$out/bin/venture" "$out/bin/venture-runtime"

    runHook postInstall
  '';

  meta = {
    description = "A Meta Quest emulator for PC VR (OpenXR)";
    homepage = "https://github.com/Villagers654/Venture";
    license = lib.licenses.gpl3Plus;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "venture";
  };
}
