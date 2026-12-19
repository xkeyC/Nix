# NVIDIA 驱动（open 内核模块）、Docker + NVIDIA 容器工具链、CUDA。
{ config, pkgs, ... }:

{
  hardware.graphics.enable = true;
  services.xserver.videoDrivers = [ "nvidia" ];
  hardware.nvidia = {
    open = true;
    modesetting.enable = true;
    nvidiaSettings = true;
    # nixpkgs 用 patchelf 处理后的 nvidia-smi / nvidia-cuda-mps-control / nvidia-powerd
    # 带有重叠的 LOAD 段：后映射的只读段覆盖了 .dynamic 所在的页，ld.so 启动时写入 DT_DEBUG
    # 就会段错误（ksystemstats 的 GPU 监控会不停触发 coredump）。这里在 fixup 之后修正段权限。
    # Xid 109 (CTX SWITCH TIMEOUT) on 4090: LMB 推荐 621.01+。
    # 621.73.07 是 Vulkan beta，nixpkgs 的 vulkan_beta 还停在 621.73.04，这里沿用它的参数只换版本和哈希；
    # nixpkgs 跟上后改回 nvidiaPackages.vulkan_beta。
    package = (config.boot.kernelPackages.nvidiaPackages.mkDriver rec {
      version = "621.73.07";
      persistencedVersion = "620.85.02";
      settingsVersion = "620.85.02";
      sha256_64bit = "sha256-1RiQRR6VT0p86YdRQ1eIPeMWhPd/2TYB+z+0NhcRIbA=";
      openSha256 = "sha256-azNI8AlryXaw+LJpjvh4E7lX6651MqjYDEvM6cnBeqI=";
      settingsSha256 = "sha256-FNI2CPrH4Bwde4lHH4jiR8veuZLkz9mzJqnYfRRkMws=";
      persistencedSha256 = "sha256-VpnStvOPKS7teaUY3enObBuDSaS4F1p71ZyXBV8T8as=";
      url = "https://developer.nvidia.com/downloads/assets/gameworks/downloads/secure/Vulkan_Beta_Drivers/NVIDIA-Linux-x86_64-${version}.run";
    }).overrideAttrs (old: {
      nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ pkgs.python3 ];
      postFixup = (old.postFixup or "") + ''
        python3 -I ${./packages/fix-overlapping-load-segments.py} $bin/bin/*
      '';
    });
  };

  virtualisation.docker.enable = true;
  hardware.nvidia-container-toolkit.enable = true;
  virtualisation.docker.daemon.settings.features.cdi = true;

  environment.systemPackages = with pkgs; [
    cudaPackages_13.cudatoolkit
  ];
}
