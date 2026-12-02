# qBittorrent Enhanced Edition 上游 release 的 AppImage（自带 Qt 和 libtorrent）。
# 升级：改 version，再用 nix store prefetch-file 取新的 hash。
{ appimageTools, fetchurl }:

let
  pname = "qbittorrent-enhanced";
  version = "5.3.1.10";

  src = fetchurl {
    url = "https://github.com/c0re100/qBittorrent-Enhanced-Edition/releases/download/release-${version}/qBittorrent-Enhanced-Edition-x86_64.AppImage";
    hash = "sha256-VpsShT7Tveuw/jededXERMQ8YaZWzxel8tE1BMSyxXk=";
  };

  contents = appimageTools.extract { inherit pname version src; };
in
appimageTools.wrapType2 {
  inherit pname version src;

  # 和 AppRun 一样：用 GTK 主题，OpenSSL 不读系统配置，证书走系统的。
  # KDE 会话的 QT_PLUGIN_PATH 指向系统 Qt 的插件，和自带的 Qt 版本不一致，会加载失败。
  profile = ''
    unset QT_PLUGIN_PATH QML2_IMPORT_PATH NIXPKGS_QT6_QML_IMPORT_PATH
    export QT_QPA_PLATFORMTHEME=gtk3
    unset QT_STYLE_OVERRIDE
    export OPENSSL_CONF=/nonexistent
    export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
  '';

  # 不装 .desktop：启动入口在 qbittorrent.nix 里，要先进入网络命名空间。
  extraInstallCommands = ''
    mkdir -p $out/share
    cp -r ${contents}/usr/share/icons $out/share/
  '';
}
