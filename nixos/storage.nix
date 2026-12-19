# 常驻挂载的本地 NTFS 数据盘与局域网 SMB 共享，归主桌面用户所有。NTFS 磁盘 UUID 在 private/default.nix。
#
# 用 Linux 7.1 起内核自带的新 ntfs 驱动（Namjae Jeon，原 NTFSPlus），不用 ntfs3：
# 2026-10 在 ntfs3 下这两块盘反复出现 MFT / $Bitmap / 属性列表损坏，丢失过一个 2.9 GB 的 QQ 数据库。
# errors=remount-ro：驱动发现元数据错误时把盘重新挂载为只读，防止在损坏的结构上继续写入。
# 盘卡只读（强制重启、断电后 dirty）时运行 ntfs-fix-all（packages/ntfs-fix-all）：先在快照上演练修复、
# 列出会丢弃的条目，确认后再修真盘并重新挂载。手动修盘用 ntfsprogs-plus 的 fsck.ntfs（先 -n 只读检查）。
{ pkgs, lib, ... }:

let
  ntfsOptions = [ "uid=1000" "gid=100" "umask=022" "errors=remount-ro" "nofail" ];
in
{
  # noCheck：安装 fsck.ntfs 之后，systemd 会在每次开机时自动检查（并修复）这两块盘；
  # 1.0 版的工具还不够可靠，不让它在开机时自动修改，修盘一律手动进行。
  fileSystems."/mnt/data" = {
    fsType = "ntfs";
    options = ntfsOptions;
    noCheck = true;
  };
  fileSystems."/mnt/application" = {
    fsType = "ntfs";
    options = ntfsOptions;
    noCheck = true;
  };

  # 局域网 SMB 共享，systemd 按需自动挂载且挂上后保持常驻：
  #   - x-systemd.automount + noauto + nofail：开机不阻塞，访问 /mnt/net_data 时自动挂载；
  #   - _netdev：关机/重启前先卸载再断网，避免卡关机；
  #   - 凭据放在本机 /etc/nixos/smb-secrets（0600，root:root，不进 git 与 /nix/store）：
  #       username=xkeyc
  #       password=<密码>
  fileSystems."/mnt/net_data" = {
    device = "//192.168.6.1/Data";
    fsType = "cifs";
    options = [
      "x-systemd.automount"
      "noauto"
      "nofail"
      "_netdev"
      "x-systemd.device-timeout=5s"
      "x-systemd.mount-timeout=5s"
      "credentials=/etc/nixos/smb-secrets"
      "uid=1000"
      "gid=100"
      "file_mode=0644"
      "dir_mode=0755"
      "iocharset=utf8"
    ];
  };

  # 数据盘挂载前确保内核 ntfs 驱动已加载。
  boot.kernelModules = [ "ntfs" ];

  # ntfs 驱动的补丁：packages/ntfs/ 下的 *.patch 按文件名顺序应用。每个补丁的来源、
  # 为什么要带、什么时候删，见 packages/ntfs/README.md。
  boot.kernelPatches = map (file: {
    name = "ntfs-" + lib.removeSuffix ".patch" file;
    patch = ./packages/ntfs + "/${file}";
  }) (lib.filter (lib.hasSuffix ".patch") (lib.attrNames (builtins.readDir ./packages/ntfs)));

  environment.systemPackages = [
    pkgs.ntfsprogs-plus
    (pkgs.callPackage ./packages/ntfs-fix-all { })
    pkgs.cifs-utils
  ];
}
