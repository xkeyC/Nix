# TrueGear Player：触介（TrueGear）体感服的 Linux 客户端、后台守护进程与效果编辑器。
#
# 上游 https://truegear.cn/linuxDownload 发布闭源预编译包（.deb / .rpm / .AppImage）。
# .deb 里包含三个 .NET 8 单文件自包含可执行文件：
#   * /usr/lib/truegear/app/TrueGear.App（Avalonia 控制面板）
#   * /usr/lib/truegear/daemon/TrueGear.Daemon（通过 BlueZ D-Bus 连接 BLE 背心，暴露 ws://127.0.0.1:18233/v1/tact/）
#   * /usr/lib/truegear/editor/TrueGear.Editor（Avalonia 效果编辑器）
#
# .NET 单文件可执行文件把程序集打包追加在 ELF 末尾并在二进制里记录偏移，patchelf 或 strip
# 会破坏偏移导致无法启动。这里保留原样 ELF（dontPatchELF / dontStrip），放进统一的 FHS 环境运行，
# 保持上游 /usr/lib/truegear/{app,daemon,editor} 布局不变：
#   * TrueGear.App 启动时优先调用 `systemctl --user start truegear-daemon`（用户服务由 vr/truegear.nix 注册，
#     不开机自启，打开面板时拉起、退出时停止）；若用户服务不可用，则退回直接运行 /usr/lib/truegear/daemon/TrueGear.Daemon。
#   * 面板内点击编辑效果会直接调用 /usr/lib/truegear/editor/TrueGear.Editor。
#   * 同时附带 wine 与 protontricks，供部分需要配套 Windows 程序的游戏使用。
{ lib
, stdenvNoCC
, fetchurl
, dpkg
, buildFHSEnv
, writeShellScript
, runtimeShell
}:

let
  pname = "truegear-player";
  version = "1.25";

  unwrapped = stdenvNoCC.mkDerivation {
    pname = "${pname}-unwrapped";
    inherit version;

    src = fetchurl {
      url = "https://static.truegear.cn/player/truegear-player_${version}_amd64.deb";
      hash = "sha256-5+l4x4eRmLk901u8b+XoU2+e6XGPnC39iUD4gNLH/a8=";
    };

    nativeBuildInputs = [ dpkg ];
    dontConfigure = true;
    dontBuild = true;
    # .NET 单文件包末尾附带 bundle，修改 ELF 会破坏偏移。
    dontPatchELF = true;
    dontStrip = true;

    unpackPhase = "dpkg-deb -x $src .";
    installPhase = ''
      runHook preInstall
      mkdir -p $out
      cp -r usr/. $out/
      chmod -R go-w $out
      runHook postInstall
    '';
  };

  fhs = buildFHSEnv {
    pname = "${pname}-fhs";
    inherit version;

    targetPkgs = pkgs: with pkgs; [
      unwrapped
      # .NET 8 运行时与 dlopen 依赖
      stdenv.cc.cc.lib
      zlib
      icu
      openssl
      krb5
      # SkiaSharp / HarfBuzz / 字体
      fontconfig
      freetype
      # Avalonia X11 / FreeDesktop / GPU
      libGL
      vulkan-loader
      libice
      libsm
      libx11
      libxcursor
      libxext
      libxi
      libxrandr
      libxfixes
      libxrender
      glib
      gtk3
      dbus
      # 守护进程启停、链接打开、Wine / Proton 配套启动
      systemd
      procps
      coreutils
      xdg-utils
      wineWow64Packages.stable
      protontricks
    ];

    runScript = writeShellScript "${pname}-fhs-run" ''
      exec "$@"
    '';
  };
in
stdenvNoCC.mkDerivation {
  inherit pname version;
  dontUnpack = true;

  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin $out/share

    cat > $out/bin/truegear-player <<EOF
    #!${runtimeShell}
    exec ${fhs}/bin/${pname}-fhs /usr/lib/truegear/app/TrueGear.App "\$@"
    EOF

    cat > $out/bin/truegear-daemon <<EOF
    #!${runtimeShell}
    exec ${fhs}/bin/${pname}-fhs /usr/lib/truegear/daemon/TrueGear.Daemon "\$@"
    EOF

    cat > $out/bin/truegear-editor <<EOF
    #!${runtimeShell}
    exec ${fhs}/bin/${pname}-fhs /usr/lib/truegear/editor/TrueGear.Editor "\$@"
    EOF

    chmod +x $out/bin/truegear-player $out/bin/truegear-daemon $out/bin/truegear-editor

    cp -r ${unwrapped}/share/icons $out/share/

    install -Dm644 ${unwrapped}/share/applications/truegear.desktop \
      $out/share/applications/truegear.desktop
    substituteInPlace $out/share/applications/truegear.desktop \
      --replace-fail 'Exec=/usr/lib/truegear/app/TrueGear.App' "Exec=$out/bin/truegear-player"

    install -Dm644 ${unwrapped}/share/applications/truegear-editor.desktop \
      $out/share/applications/truegear-editor.desktop
    substituteInPlace $out/share/applications/truegear-editor.desktop \
      --replace-fail 'Exec=/usr/lib/truegear/editor/TrueGear.Editor %f' "Exec=$out/bin/truegear-editor %f"

    runHook postInstall
  '';

  passthru = { inherit unwrapped fhs; };

  meta = {
    description = "TrueGear haptic vest control panel, daemon, and effect editor";
    homepage = "https://truegear.cn/linuxDownload";
    license = lib.licenses.unfree;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = pname;
  };
}
