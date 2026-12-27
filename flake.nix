{
  description = "ai-max-395：Ryzen AI MAX+ 395 无头服务器的 NixOS 配置";

  inputs = {
    # 与 main 分支（xkeyc-nixos）同一个 nixos-unstable 提交，便于共用本地 store 与镜像缓存。
    # 升级：修改提交号，再执行 `nix flake update nixpkgs`。
    nixpkgs.url = "github:NixOS/nixpkgs/2786a2a72088ecf32aea5b3ec52099e6a7cff78f";

    # Gufo：Strix Halo 推理引擎，用 fork 的 xkeyc-stable-patch 分支 = 上游 v0.45.0
    # 加自己的补丁（/metrics 缓存用量、按强度的思考预算等）。不 follow 本仓库的 nixpkgs：它自带 ROCm 10.1 的 nixpkgs，
    # 依赖走 gufo.cachix.org；gufo 本身 cachix 上没有，在 395 上编（约 10 分钟）。
    # 升级：在 fork 里把上游新 release tag merge 进 xkeyc-stable-patch 并 push，再 `nix flake update gufo`。
    gufo.url = "github:xkeyC/gufo/xkeyc-stable-patch";

    # NemoChonk 备用服务钉在升级前的 Gufo（v0.43.0+7 + 补丁）：扩展是按那版 SDK 写的，新版没验证过。
    gufo-nemochonk.url = "github:xkeyC/gufo/fc2d219fc698852777bcca8a6651e503564cbeb4";

    # NemoChonk 的 gufo 扩展（lucasmcoleman/nemochonk-gufo-extension 0.1.8）加我们的视觉支持（Pixtral 视觉塔），
    # fork 的 xkeyc-vision 分支。按 gufo 的 SDK 编成扩展模块（nemochonk.nix）。
    nemochonk-ext = {
      url = "github:xkeyC/nemochonk-gufo-extension/xkeyc-vision";
      flake = false;
    };
  };

  outputs = { nixpkgs, ... }@inputs: {
    nixosConfigurations.ai-max-395 = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      specialArgs = { inherit inputs; };
      modules = [
        ./hardware-configuration.nix
        ./configuration.nix
        ./llm.nix
        ./gufo.nix
        ./nemochonk.nix
        ./xprobe.nix
      ];
    };
  };
}
