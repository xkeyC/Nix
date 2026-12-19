# ntfs-fix-all：一条命令检查并修复所有 NTFS 数据盘（强制重启/断电后卡只读时用）。
#
# 先在 dm 快照上完整演练一遍修复（真盘保持只读挂载、不写入），对比修复前后的 MFT，列出会丢弃/挪走的
# 文件和 ntfsck 报告的问题；输入 yes 后才卸载真盘、照同样步骤修复、复查、读写挂载回去。
# 另外会清理 ntfsck 1.0 查不出的孤立扩展 MFT 记录（2026-12-13 那次 dirty 的原因）。详见 ntfs_fix_all.py。
#
# ntfs3g 只取 ntfsfix 的绝对路径，不放进 PATH：它带 mount.ntfs，会让 `mount /mnt/data` 挂成 FUSE。
{ lib
, writers
, ntfsprogs-plus
, ntfs3g
, util-linux
, lvm2
, psmisc
, coreutils
, systemd
}:

writers.writePython3Bin "ntfs-fix-all" {
  flakeIgnore = [ "E501" "W503" ];
  makeWrapperArgs = [
    "--prefix" "PATH" ":" (lib.makeBinPath [ util-linux lvm2.bin psmisc coreutils systemd ])
    "--set" "NTFS_FIX_ALL_NTFSCK" "${ntfsprogs-plus}/bin/ntfsck"
    "--set" "NTFS_FIX_ALL_NTFSFIX" "${ntfs3g}/bin/ntfsfix"
  ];
} (builtins.readFile ./ntfs_fix_all.py)
