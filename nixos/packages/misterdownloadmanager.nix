# Mister Download Manager（MDM）：纯 Rust 编写的开源下载管理器（https://github.com/anefzaoui/misterdownloadmanager）。
#
# 直接使用上游 GitHub Actions 构建的 x86_64 .deb（含主程序、CLI、MCP、浏览器 Native Messaging Host、
# 桌面入口、图标与内置 Chromium/Firefox 扩展文件）。
# 二进制本身静态链接绝大多数依赖，仅动态链接 glibc / libstdc++ / libgcc_s，运行时 dlopen
# Wayland / X11 / OpenGL / EGL / Vulkan / xkbcommon / D-Bus / GTK3；通过 autoPatchelfHook 将这些库
# 写入 RUNPATH，保留真实 ELF 作为 $out/bin/misterdownloadmanager，便于其按同目录定位 nmhost。
#
# 升级：修改下方 version 与 hash（对应上游 SHA256SUMS.txt 中的 linux-x86_64.deb）。
{ lib
, stdenv
, fetchurl
, dpkg
, autoPatchelfHook
, dbus
, gtk3
, libglvnd
, libx11
, libxcb
, libxcursor
, libxi
, libxkbcommon
, libxrender
, vulkan-loader
, wayland
}:

stdenv.mkDerivation (finalAttrs: {
  pname = "misterdownloadmanager";
  version = "0.6.1";

  src = fetchurl {
    url = "https://github.com/anefzaoui/misterdownloadmanager/releases/download/v${finalAttrs.version}/MisterDownloadManager-${finalAttrs.version}-linux-x86_64.deb";
    hash = "sha256-Uhap6qwf9roSmn9egUKlu5fQtyxEB9ZImCplw/jjWAw=";
  };

  nativeBuildInputs = [
    dpkg
    autoPatchelfHook
  ];

  buildInputs = [
    stdenv.cc.cc.lib
  ];

  # 运行时 dlopen 的图形、窗口与桌面集成库（不在 ELF NEEDED 里）。
  runtimeDependencies = map lib.getLib [
    dbus
    gtk3
    libglvnd
    libx11
    libxcb
    libxcursor
    libxi
    libxkbcommon
    libxrender
    vulkan-loader
    wayland
  ];

  unpackPhase = "dpkg-deb -x $src .";

  dontConfigure = true;
  dontBuild = true;
  dontStrip = true;

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/bin" "$out/share" "$out/lib" "$out/etc"
    cp -a usr/bin/. "$out/bin/"
    cp -a usr/share/. "$out/share/"
    cp -a usr/lib/. "$out/lib/"
    cp -a etc/. "$out/etc/"

    substituteInPlace "$out/share/applications/misterdownloadmanager.desktop" \
      --replace-fail "Exec=misterdownloadmanager %U" "Exec=$out/bin/misterdownloadmanager %U"

    for manifest in \
      "$out/etc/chromium/native-messaging-hosts/com.misterdownloadmanager.host.json" \
      "$out/etc/opt/chrome/native-messaging-hosts/com.misterdownloadmanager.host.json" \
      "$out/etc/opt/edge/native-messaging-hosts/com.misterdownloadmanager.host.json" \
      "$out/lib/mozilla/native-messaging-hosts/com.misterdownloadmanager.host.json"; do
      substituteInPlace "$manifest" \
        --replace-fail "/usr/bin/misterdownloadmanager-nmhost" "$out/bin/misterdownloadmanager-nmhost"
    done

    runHook postInstall
  '';

  meta = {
    description = "Open-source download manager written from scratch in pure Rust";
    homepage = "https://github.com/anefzaoui/misterdownloadmanager";
    license = lib.licenses.gpl3Only;
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    mainProgram = "misterdownloadmanager";
  };
})
