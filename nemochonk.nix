# NemoChonk-Nano-95B-A7B-Preview（Mistral，2026-12）：Gufo 加 NemoChonk 扩展，:8731，和 gufo.nix 的 Qwen 轮流用
# （`local.llmEngine`，两个服务互相 Conflicts）。
#
# 模型：官方 safetensors（rev 734979ee，/srv/models/mistral-NemoChonk-Nano-95B-A7B-Preview，sha256 见同目录 files.txt）。
# 专家本来就是 MXFP4，其余 BF16；扩展加载时把稠密权重转成 int8，约 57 GiB GTT，视觉塔另占 3.3 GiB。
# 视觉：我们给扩展补的 Pixtral 视觉塔（fp16 激活，和 float32 参考实现差 NMSE < 3e-3；预处理与 mistral_common 逐位一致）。
# 4 个会话（和 Qwen 服务一致），每个按 262k 预留：加载后显存约 76 GB。会话轮流解码（没有跨会话批量），
# 几路同时生成时总速度约等于单路（约 50 tok/s）。
# 缓存：RAM 一级按 Gufo 自动预算（可固定内存的一半，约 28 GB），SSD 二级 64 GiB，重启后可复用。
#
# 入站和出站限制同 gufo.nix（端口在那里放行）。
{ config, lib, inputs, pkgs, ... }:

let
  system = pkgs.stdenv.hostPlatform.system;
  gufo = inputs.gufo.lib.${system}.withExtensionModules { extensions = [ inputs.nemochonk-ext ]; };
  port = 8731;
  model = "/srv/models/mistral-NemoChonk-Nano-95B-A7B-Preview";
  allowed = [ "192.168.0.0/16" "100.64.0.0/10" ];
in
{
  systemd.tmpfiles.rules = [
    "d /srv/cache/gufo-nemochonk 0700 gufo gufo -"
    "h /srv/cache/gufo-nemochonk - - - - +C"
  ];

  systemd.services.gufo-nemochonk = {
    description = "Gufo LLM server (NemoChonk-Nano-95B-A7B-Preview) on :${toString port}";
    wantedBy = lib.mkIf (config.local.llmEngine == "nemochonk") [ "multi-user.target" ];
    conflicts = [ "gufo.service" ];
    after = [ "network-online.target" "systemd-tmpfiles-setup.service" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      User = "gufo";
      Group = "gufo";
      StateDirectory = "gufo";
      Environment = [ "HOME=/var/lib/gufo" ];
      # 上下文 262k（扩展实测 243k 的大海捞针能找到）；思考默认 low，和 Qwen 服务一致；输出上限 16384（含思考）。
      ExecStart = lib.concatStringsSep " " [
        "${gufo}/bin/gufo serve llm --host 0.0.0.0 --port ${toString port}"
        "--model ${model} --speculative mtp --served-model-name nemochonk-nano-95b-a7b"
        "--context 262144 --sessions 4 --max-tokens 16384 --reasoning-effort low"
        "--cache-disk /srv/cache/gufo-nemochonk --cache-disk-bytes 68719476736"
        "--stall-timeout-ms 600000 --max-request-bytes 67108864"
      ];
      Restart = "on-failure";
      RestartSec = 5;
      LimitMEMLOCK = "infinity";
      IPAddressDeny = "any";
      IPAddressAllow = [ "localhost" ] ++ allowed ++ [ "fd7a:115c:a1e0::/48" ];
      NoNewPrivileges = true;
      ProtectHome = true;
      PrivateTmp = true;
    };
    startLimitBurst = 3;
    startLimitIntervalSec = 900;
  };
}
