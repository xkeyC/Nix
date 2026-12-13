# WE-Proton：基于 GE-Proton + DW-Proton 的定制 Proton，内置 wintun.dll、iphlpapi 路由写入、
# IP_UNICAST_IF TCP 绑网卡与 route print 等补丁，用于以路由模式运行 Windows 游戏加速器。
#
# 上游发布页：https://github.com/SHORiN-KiWATA/we-proton/releases
# 升级：查看最新 release 的 tag 和 .tar.xz 的 sha256，更新 version 与 hash。
{ lib, stdenvNoCC, fetchurl }:

stdenvNoCC.mkDerivation rec {
  pname = "we-proton";
  version = "we-proton-ge11-14-34";

  src = fetchurl {
    url = "https://github.com/SHORiN-KiWATA/we-proton/releases/download/${version}/${version}.tar.xz";
    hash = "sha256-8jJpL/JA4DsSejtgFDNpZ2FyO8dkoxroys7G7MhHJgw=";
  };

  dontConfigure = true;
  dontBuild = true;
  # 不动 Wine PE 二进制和包内符号链接（上游特别提醒不要破坏链接）。
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    mkdir -p "$out"
    cp -a . "$out/"

    # Nix store 里所有文件 mtime 都是 epoch，wineboot 不会在升级后自动重跑 wine.inf；
    # 沿用 nixpkgs mkProtonBinDerivation 的修补：前缀版本变化时删掉 .update-timestamp。
    substituteInPlace "$out/proton" \
      --replace-fail "            self.upgrade_pfx(old_ver)" \
                     "            self.upgrade_pfx(old_ver)
                if old_ver != CURRENT_PREFIX_VERSION and file_exists(self.prefix_dir + '.update-timestamp', follow_symlinks=False):
                    os.remove(self.prefix_dir + '.update-timestamp')"
    runHook postInstall
  '';

  meta = {
    description = "Custom Proton based on GE-Proton and DW-Proton with builtin wintun and routing support";
    homepage = "https://github.com/SHORiN-KiWATA/we-proton";
    license = with lib.licenses; [ bsd3 lgpl21Plus ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
  };
}
