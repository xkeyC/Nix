# Gufo：开源推理服务（OpenAI / Anthropic 兼容 API），:8731。和 nemochonk.nix 轮流占用这个端口：
# 内存装不下两个模型；`local.llmEngine` 决定开机启动哪个，另一个只定义、不自启。
# 切换：systemctl stop <当前>，systemctl start <另一个>（两个服务互相 Conflicts）。
#
# 模型：huihui v2 补丁（模式 2：ssm_out + attn_output + ffn_down_shexp，96 个 Q8_0 张量）
# 打在官方 unsloth UD-Q4_K_XL（rev d9620119）上，其余张量与官方逐位相同；生成方法见
# /srv/models/huihui-v2-patch。Gufo F32 参照：KL 0.091（官方 0.034），top-1 92.0%（95.1%）。
# MTP 头和视觉塔用官方的（与去拒答无关）。
#
# 入站：nixos-fw 只放行局域网和 tailnet（Gufo 是宿主机进程，要经过 INPUT）。
# Gufo 没有鉴权；它也不需要出站，用 systemd 的 IP 过滤只允许本机、局域网和 tailnet。
{ config, lib, inputs, pkgs, ... }:

let
  gufo = inputs.gufo.packages.${pkgs.stdenv.hostPlatform.system}.default;
  port = 8731;
  model = "/srv/models/huihui-v2-UD-Q4_K_XL/UD-Q4_K_XL/Qwen3.8-Flash-Next-UD-Q4_K_XL-00001-of-00004.gguf";
  mtp = "/srv/models/unsloth-UD-Q4_K_XL/MTP/mtp-Qwen3.8-Flash-Next-shared-Q8_0.gguf";
  mmproj = "/srv/models/unsloth-UD-Q4_K_XL/mmproj-BF16.gguf";
  allowed = [ "192.168.0.0/16" "100.64.0.0/10" ];
in
{
  options.local.llmEngine = lib.mkOption {
    type = lib.types.enum [ "qwen" "nemochonk" ];
    default = "qwen";
    description = "开机启动的模型：qwen（gufo.service）或 nemochonk（gufo-nemochonk.service），都在 :8731。";
  };

  config = {
    users.users.gufo = {
      isSystemUser = true;
      group = "gufo";
      extraGroups = [ "render" "video" ];
      home = "/var/lib/gufo";
    };
    users.groups.gufo = { };

    systemd.tmpfiles.rules = [
      # SSD 级缓存（对话检查点），只有 gufo 能读：里面是对话状态。
      "d /srv/cache/gufo 0700 gufo gufo -"
      # Gufo 自己编译时的 ccache（见下）；只有 Nix 构建用户能写。
      "d /srv/cache/gufo-ccache 2770 root nixbld -"
    ];

    # Gufo 的 package.nix 在沙箱里看到可写的 /tmp/gufo-ccache 时，C/C++ 走 ccache（4 GiB）；
    # HIP 内核按上游的设计不缓存。gufo 本身 cachix 上没有（fork），升级时在本机编，用它省一部分时间。
    # 不改变构建产物，加上它不会触发重编。
    nix.settings.extra-sandbox-paths = [ "/tmp/gufo-ccache=/srv/cache/gufo-ccache" ];

    systemd.services.gufo = {
      description = "Gufo LLM server (Qwen3.8 Flash-Next, huihui v2 abliterated) on :${toString port}";
      wantedBy = lib.mkIf (config.local.llmEngine == "qwen") [ "multi-user.target" ];
      conflicts = [ "gufo-nemochonk.service" ];
      after = [ "network-online.target" "systemd-tmpfiles-setup.service" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        User = "gufo";
        Group = "gufo";
        StateDirectory = "gufo";
        Environment = [ "HOME=/var/lib/gufo" ];
        # --accept-any-model：请求里的模型名不认识时也用本模型回答（响应里报主名），
        # 客户端写死旧名字（比如 halogen 时代的名字）或切换引擎后都不会 404。
        # 会话 4 路；每个会话按 262k 预留状态，超出内存时 Flash-Next 会共享/排队。
        # 思考默认 low；采样用 Gufo 的 Qwen 思考预设。
        # 思考按强度动态预算（--reasoning-budget-by-effort，fork 补丁）：请求没给预算时，预算 = 输出上限 × 比例，
        # max 50%、xhigh 45%、high 40%、medium 25%、low 10%、minimal 5%（至少 1024）。不设 --max-tokens：
        # 请求没给 max_tokens 时输出上限就是剩余上下文（262k − 提示），比如 low、提示 12 万 → 预算约 1.4 万。
        # 请求体上限 64 MiB（默认 8 MiB）：Codex 每轮重发整段历史里的 base64 截图，攒多了会 413。
        ExecStart = lib.concatStringsSep " " [
          "${gufo}/bin/gufo serve llm --host 0.0.0.0 --port ${toString port}"
          "--model ${model} --mmproj ${mmproj} --speculative mtp --mtp-model ${mtp}"
          "--served-model-name qwen3.8-flash-next-abliterated --accept-any-model"
          "--context 262144 --sessions 4 --reasoning-effort low --reasoning-budget-by-effort"
          "--cache-disk /srv/cache/gufo --cache-disk-bytes 137438953472"
          "--stall-timeout-ms 600000 --max-request-bytes 67108864"
        ];
        # 显卡驱动重置时 Gufo 以 75 退出（device_lost），由 systemd 拉起。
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

    # 提示缓存命中来源统计（从日志算，不需要实时）：gufo-cache-report [起始时间，默认 24 小时前]
    environment.systemPackages = [
      (pkgs.writeShellScriptBin "gufo-cache-report" ''
        since=''${1:-24 hours ago}
        ${pkgs.systemd}/bin/journalctl -u gufo --since "$since" --no-pager -o cat | ${pkgs.gawk}/bin/awk -v since="$since" '
          /event=load_completed/ { starts++ }
          /event=acquire/ {
            r = ""; t = 0; b = 0
            for (i = 1; i <= NF; i++) {
              if ($i ~ /^reuse=/) r = substr($i, 7)
              else if ($i ~ /^selected_tokens=/) t = substr($i, 17) + 0
              else if ($i ~ /^restored_bytes=/) b = substr($i, 16) + 0
            }
            n[r]++; tok[r] += t; byt[r] += b; total++
            if (t > big[r]) big[r] = t
          }
          END {
            printf "自 %s 起：取缓存 %d 次，Gufo 启动 %d 次\n", since, total, starts
            printf "%-6s %6s %7s %14s %10s %12s %10s\n", "来源", "次数", "占比", "复用 token", "最大一次", "恢复数据", "省下约"
            split("live ram disk none", order, " ")
            label["live"] = "会话"; label["ram"] = "内存"; label["disk"] = "SSD"; label["none"] = "未命中"
            for (k = 1; k <= 4; k++) {
              r = order[k]
              # 冷 prefill 约 1650 token/s（99k 实测）
              printf "%-6s %6d %6.1f%% %14d %10d %9.2f GB %8.0f s\n", label[r], n[r], total ? 100 * n[r] / total : 0, tok[r], big[r], byt[r] / 1e9, tok[r] / 1650
            }
          }'
      '')
    ];

    networking.firewall.extraCommands = lib.concatMapStrings (s: ''
      iptables -A nixos-fw -p tcp --dport ${toString port} -s ${s} -j nixos-fw-accept
    '') allowed + ''
      ip6tables -A nixos-fw -p tcp --dport ${toString port} -s fd7a:115c:a1e0::/48 -j nixos-fw-accept
    '';
  };
}
