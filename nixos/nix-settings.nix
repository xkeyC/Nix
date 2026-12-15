# Nix 本身：非自由软件许可与二进制缓存（官方、CUDA、nix-citizen）。
{ ... }:

{
  # comma 通过预构建索引查找并临时运行 nixpkgs 中的命令。
  programs.nix-index-database.comma.enable = true;
  nixpkgs.config.allowUnfree = true;
  nix.settings = {
    # 写入 store 时自动对相同文件建立硬链接去重，与 Btrfs zstd 压缩叠加省空间。
    auto-optimise-store = true;

    # 国内镜像经常卡住，直连官方缓存更快，已去掉。
    substituters = [
      "https://nix-citizen.cachix.org?priority=34"
      "https://cache.nixos-cuda.org?priority=35"
      "https://cache.nixos.org?priority=40"
    ];
    trusted-public-keys = [
      "nix-citizen.cachix.org-1:lPMkWc2X8XD4/7YPEEwXKKBg+SVbYTVrAaLA2wQTKCo="
      "cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M="
    ];
  };
}
