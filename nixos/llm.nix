# 本地 LLM 推理服务（iamwavecut/ninfer-all，支持在数据盘候选模型间切换）。
#
#   * 引擎打包见 packages/ninfer-all.nix（预编译 CUDA 13.4，含 sm_89 / RTX 4090）。
#   * 模型与各模型独立的 serve.ini 存放在 /mnt/application/LLM/models/，通过
#     /mnt/application/LLM/active.ini 指向当前选中的配置；Nix 配置本身不绑定具体模型。
#   * 用户级 systemd 服务 ninfer.service 默认不开机自启（实际使用时切到核显后按需拉起），
#     日常通过 `ninfer-ctl list|use|start|stop|restart|status|logs|vram|config|test` 管理。
#   * 同步写入 ~/.nv/nvidia-application-profiles-rc.d/50-ninfer.json，解除 NVIDIA 驱动对 CUDA
#     进程的 P2 显存降频限制（允许跑满 P0 显存频率）。
{ pkgs, ... }:

let
  ninfer-all = pkgs.callPackage ./packages/ninfer-all.nix { };

  llmRoot = "/mnt/application/LLM";
  modelsDir = "${llmRoot}/models";
  activeConfig = "${llmRoot}/active.ini";

  ninferCtl = pkgs.writeShellApplication {
    name = "ninfer-ctl";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      findutils
      gawk
      gnugrep
      gnused
      iproute2
      jq
      systemd
      util-linux
    ];
    text = ''
      SERVICE="ninfer.service"
      MODELS_DIR="${modelsDir}"
      ACTIVE_CONFIG="${activeConfig}"
      NVIDIA_SMI="/run/current-system/sw/bin/nvidia-smi"

      get_cfg() {
        local file="$1" key="$2" default="$3" val
        if [ ! -f "$file" ]; then
          echo "$default"
          return
        fi
        val="$(grep -E "^[[:space:]]*''${key}[[:space:]]*=" "$file" 2>/dev/null | tail -n1 | cut -d= -f2- | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/^"//;s/"$//' || true)"
        echo "''${val:-$default}"
      }

      active_model_path() {
        get_cfg "$ACTIVE_CONFIG" "model" ""
      }

      active_base_url() {
        local host port
        host="$(get_cfg "$ACTIVE_CONFIG" "host" "0.0.0.0")"
        port="$(get_cfg "$ACTIVE_CONFIG" "port" "8080")"
        if [ "$host" = "0.0.0.0" ] || [ "$host" = "::" ]; then
          host="127.0.0.1"
        fi
        echo "http://''${host}:''${port}"
      }

      lan_ip() {
        ip -4 -o addr show scope global up 2>/dev/null \
          | awk '$2 !~ /^(docker|br-|veth|FlClash|tailscale|virbr)/ {split($4, a, "/"); print a[1]; exit}' || true
      }

      print_endpoints() {
        local base_url host port lip
        base_url="$(active_base_url)"
        host="$(get_cfg "$ACTIVE_CONFIG" "host" "0.0.0.0")"
        port="$(get_cfg "$ACTIVE_CONFIG" "port" "8080")"
        echo "📡 本机 API:      ''${base_url}/v1"
        if [ "$host" = "0.0.0.0" ] || [ "$host" = "::" ]; then
          lip="$(lan_ip)"
          if [ -n "$lip" ]; then
            echo "🌐 局域网 API:    http://''${lip}:''${port}/v1"
            echo "🌐 局域网 WebUI:  http://''${lip}:''${port}/"
          fi
        fi
      }

      active_model_id() {
        local mpath fallback
        mpath="$(active_model_path)"
        fallback="$(basename "''${mpath:-model}" .ninfer)"
        get_cfg "$ACTIVE_CONFIG" "model-id" "$fallback"
      }

      # 返回候选 .ninfer 列表（按路径排序，深度 1..3）
      discover_models() {
        [ -d "$MODELS_DIR" ] || return 0
        find "$MODELS_DIR" -maxdepth 3 -type f -name '*.ninfer' 2>/dev/null | sort
      }

      # 给定 .ninfer 路径，返回它对应的展示名（相对 MODELS_DIR 去掉后缀）
      display_name() {
        local p="$1" rel
        rel="''${p#"$MODELS_DIR"/}"
        echo "''${rel%.ninfer}"
      }

      # 给定 .ninfer 路径，返回对应配置文件路径（同目录 serve.ini，若在 models 根目录则为 <stem>.ini）
      config_for_model() {
        local p="$1" dir stem
        dir="$(dirname "$p")"
        stem="$(basename "$p" .ninfer)"
        if [ "$dir" = "$MODELS_DIR" ]; then
          echo "''${MODELS_DIR}/''${stem}.ini"
        else
          echo "''${dir}/serve.ini"
        fi
      }

      ensure_model_config() {
        local mpath="$1" cpath mid
        cpath="$(config_for_model "$mpath")"
        if [ ! -f "$cpath" ]; then
          mid="$(basename "$(dirname "$mpath")")"
          [ "$mid" = "models" ] && mid="$(basename "$mpath" .ninfer)"
          cat >"$cpath" <<EOF
      ; 自动生成的默认配置，可运行 ninfer-ctl config edit 调整参数。
      model           = ''${mpath}
      model-id        = ''${mid}
      host            = 0.0.0.0
      port            = 8080
      max-context     = 131072
      max-concurrency = 1
      kv-dtype        = int8
      prefill-chunk   = 1024
      host-kv-mib     = 8192
      EOF
          echo "📝 已为该模型生成默认配置：$cpath"
        fi
        echo "$cpath"
      }

      gpu_free_mib() {
        "$NVIDIA_SMI" --query-gpu=memory.free --format=csv,noheader,nounits 2>/dev/null | head -n1 | tr -d '[:space:]' || echo "0"
      }

      gpu_summary() {
        "$NVIDIA_SMI" --query-gpu=name,memory.used,memory.free,memory.total,temperature.gpu,pstate,clocks.mem --format=csv,noheader 2>/dev/null || echo "nvidia-smi unavailable"
      }

      wait_ready() {
        local base_url="$1" timeout="''${2:-120}" i=0
        printf "等待服务就绪 (%s/health)" "$base_url"
        while [ "$i" -lt "$timeout" ]; do
          if ! systemctl --user is-active --quiet "$SERVICE"; then
            echo ""
            echo "❌ 服务已退出，最近日志："
            journalctl --user -u "$SERVICE" -n 25 --no-pager
            return 1
          fi
          if curl -fsS --max-time 2 "''${base_url}/health" >/dev/null 2>&1; then
            echo " ✅"
            return 0
          fi
          printf "."
          sleep 1
          i=$((i + 1))
        done
        echo ""
        echo "⚠️ 等待超时（''${timeout}s），请查看日志：ninfer-ctl logs -f"
        return 1
      }

      check_preconditions() {
        local force="''${1:-0}" mpath fsize_mib need_mib free_mib
        if ! mountpoint -q /mnt/application; then
          echo "❌ /mnt/application 未挂载，模型文件在该分区上。"
          return 1
        fi
        if [ ! -f "$ACTIVE_CONFIG" ]; then
          echo "❌ 尚未选择激活模型（缺少 $ACTIVE_CONFIG）。"
          echo "   请先运行：ninfer-ctl list && ninfer-ctl use <编号或名称>"
          return 1
        fi
        mpath="$(active_model_path)"
        if [ -z "$mpath" ] || [ ! -f "$mpath" ]; then
          echo "❌ 激活配置中的模型文件不存在：''${mpath:-<空>}"
          echo "   请运行 ninfer-ctl list 检查可用模型并用 ninfer-ctl use 切换。"
          return 1
        fi
        # 按模型文件体积 + 2.5 GiB 估算最低建议空闲显存，避免忘记切核显导致 OOM
        fsize_mib=$(( $(stat -c%s "$mpath") / 1048576 ))
        need_mib=$(( fsize_mib + 2560 ))
        free_mib="$(gpu_free_mib)"
        if [ "$force" != "1" ] && [ "''${free_mib:-0}" -lt "$need_mib" ]; then
          echo "⚠️ 当前 GPU 可用显存 ''${free_mib} MiB，低于该模型估算所需 ''${need_mib} MiB（模型文件 ''${fsize_mib} MiB + KV/运行开销）。"
          echo "   请确认已将桌面切换至核显，或关闭占用显存的桌面程序。"
          echo ""
          "$NVIDIA_SMI" --query-compute-apps=pid,process_name,used_memory --format=csv,noheader 2>/dev/null || true
          echo ""
          echo "如仍要强制启动，请运行：ninfer-ctl start --force"
          return 1
        fi
      }

      cmd_list() {
        if ! mountpoint -q /mnt/application; then
          echo "❌ /mnt/application 未挂载。"
          return 1
        fi
        local active_m idx=0 m name size_gb mark cpath cfg_tag
        active_m="$(active_model_path)"
        echo "候选模型目录：$MODELS_DIR"
        echo ""
        while IFS= read -r m; do
          [ -n "$m" ] || continue
          idx=$((idx + 1))
          name="$(display_name "$m")"
          size_gb="$(du -h "$m" | cut -f1)"
          cpath="$(config_for_model "$m")"
          cfg_tag="默认"
          [ -f "$cpath" ] && cfg_tag="已有配置"
          mark=" "
          [ "$m" = "$active_m" ] && mark="*"
          printf " %s [%d] %-45s %7s  (%s)\n" "$mark" "$idx" "$name" "$size_gb" "$cfg_tag"
        done < <(discover_models)

        if [ "$idx" -eq 0 ]; then
          echo "（未找到任何 .ninfer 模型文件）"
        else
          echo ""
          echo "提示：带 * 为当前激活模型；使用 \`ninfer-ctl use <编号|名称> [--restart]\` 切换。"
        fi
      }

      cmd_use() {
        local target="" do_restart=0
        while [ $# -gt 0 ]; do
          case "$1" in
            --restart|-r) do_restart=1 ;;
            *) target="$1" ;;
          esac
          shift
        done

        if ! mountpoint -q /mnt/application; then
          echo "❌ /mnt/application 未挂载。"
          return 1
        fi

        mapfile -t models < <(discover_models)
        if [ "''${#models[@]}" -eq 0 ]; then
          echo "❌ 在 $MODELS_DIR 中未找到任何 .ninfer 模型文件。"
          return 1
        fi

        if [ -z "$target" ]; then
          cmd_list
          echo ""
          read -r -p "请输入要切换的模型编号或关键字: " target
          [ -n "$target" ] || { echo "已取消。"; return 0; }
        fi

        local chosen="" matches=() m name
        if [[ "$target" =~ ^[0-9]+$ ]] && [ "$target" -ge 1 ] && [ "$target" -le "''${#models[@]}" ]; then
          chosen="''${models[$((target - 1))]}"
        else
          for m in "''${models[@]}"; do
            name="$(display_name "$m")"
            if [ "$name" = "$target" ] || [ "$(basename "$m" .ninfer)" = "$target" ] || [ "$(basename "$(dirname "$m")")" = "$target" ]; then
              chosen="$m"
              break
            fi
            if [[ "''${name,,}" == *"''${target,,}"* ]]; then
              matches+=("$m")
            fi
          done
          if [ -z "$chosen" ]; then
            if [ "''${#matches[@]}" -eq 1 ]; then
              chosen="''${matches[0]}"
            elif [ "''${#matches[@]}" -gt 1 ]; then
              echo "❌ 关键字 \"$target\" 匹配到多个候选模型，请指定更精确的名称或编号："
              for m in "''${matches[@]}"; do
                echo "  - $(display_name "$m")"
              done
              return 1
            else
              echo "❌ 未找到匹配 \"$target\" 的候选模型。运行 \`ninfer-ctl list\` 查看可用列表。"
              return 1
            fi
          fi
        fi

        local cpath
        cpath="$(ensure_model_config "$chosen" | tail -n1)"
        ln -sfn "$cpath" "$ACTIVE_CONFIG"
        echo "✅ 已切换激活模型：$(display_name "$chosen")"
        echo "   配置文件：$cpath -> $ACTIVE_CONFIG"

        if [ "$do_restart" -eq 1 ]; then
          cmd_restart
        elif systemctl --user is-active --quiet "$SERVICE"; then
          echo "ℹ️  服务当前仍在运行旧模型，运行 \`ninfer-ctl restart\` 使新模型生效。"
        fi
      }

      cmd_restart() {
        local force=0
        [ "''${1:-}" = "--force" ] && force=1
        systemctl --user stop "$SERVICE" || true
        sleep 1
        check_preconditions "$force"
        local base_url
        base_url="$(active_base_url)"
        echo "🔄 正在重启 ''${SERVICE}（$(active_model_id)）..."
        systemctl --user start "$SERVICE"
        wait_ready "$base_url" 120
        echo "🎮 GPU 状态: $(gpu_summary)"
      }

      usage() {
        cat <<EOF
      ninfer-ctl — NInfer-all 用户级服务与多模型管理工具

      用法:
        ninfer-ctl list                         列出 /mnt/application/LLM/models 下的候选模型
        ninfer-ctl use [编号|名称] [--restart]  切换当前激活模型（支持按编号或名称模糊匹配）
        ninfer-ctl start [--force]              检查显存并启动服务，等待 /health 就绪
        ninfer-ctl stop                         停止服务并释放显存
        ninfer-ctl restart [--force]            重启服务
        ninfer-ctl status                       查看当前模型、服务状态、显存与健康检查
        ninfer-ctl logs [-f] [N]                查看日志（默认最近 50 行，-f 实时跟踪）
        ninfer-ctl vram                         查看 GPU 显存占用与进程列表
        ninfer-ctl config [edit]                查看或编辑当前激活模型的 serve.ini
        ninfer-ctl test [提示词]                 向当前服务发送一次测试对话
      EOF
      }

      cmd="''${1:-status}"
      shift || true

      case "$cmd" in
        list|ls)
          cmd_list
          ;;
        use|switch)
          cmd_use "$@"
          ;;
        start)
          force=0
          [ "''${1:-}" = "--force" ] && force=1
          if systemctl --user is-active --quiet "$SERVICE"; then
            echo "ℹ️  ''${SERVICE} 已在运行中 ($(active_base_url)/v1, model=$(active_model_id))"
            exit 0
          fi
          check_preconditions "$force"
          base_url="$(active_base_url)"
          echo "🚀 正在启动 ''${SERVICE}（$(active_model_id)）..."
          systemctl --user start "$SERVICE"
          wait_ready "$base_url" 120
          print_endpoints
          echo "🧠 Model ID:      $(active_model_id)"
          echo "🎮 GPU 状态:       $(gpu_summary)"
          ;;
        stop)
          echo "🛑 正在停止 ''${SERVICE} ..."
          systemctl --user stop "$SERVICE"
          sleep 1
          echo "✅ 已停止。当前 GPU 状态：$(gpu_summary)"
          ;;
        restart)
          cmd_restart "$@"
          ;;
        status)
          echo "=== 当前激活模型 ==="
          if [ -L "$ACTIVE_CONFIG" ] || [ -f "$ACTIVE_CONFIG" ]; then
            echo "配置: $(readlink -f "$ACTIVE_CONFIG" 2>/dev/null || echo "$ACTIVE_CONFIG")"
            echo "模型: $(active_model_path)"
            echo "Model ID: $(active_model_id)"
          else
            echo "未设置（运行 ninfer-ctl list / ninfer-ctl use 选择模型）"
          fi
          echo ""
          echo "=== Systemd 状态 ==="
          systemctl --user status "$SERVICE" --no-pager || true
          echo ""
          echo "=== GPU 状态 ==="
          gpu_summary
          echo ""
          base_url="$(active_base_url)"
          echo "=== API 健康检查 (''${base_url}) ==="
          if curl -fsS --max-time 2 "''${base_url}/health" 2>/dev/null; then
            echo ""
            curl -fsS --max-time 2 "''${base_url}/v1/models" 2>/dev/null | jq -r '.data[].id' 2>/dev/null | sed 's/^/已加载模型: /' || true
          else
            echo "未运行或尚未就绪"
          fi
          ;;
        logs)
          if [ "''${1:-}" = "-f" ]; then
            exec journalctl --user -u "$SERVICE" -f -n "''${2:-50}"
          else
            exec journalctl --user -u "$SERVICE" -n "''${1:-50}" --no-pager
          fi
          ;;
        vram)
          exec "$NVIDIA_SMI"
          ;;
        config)
          if [ ! -f "$ACTIVE_CONFIG" ]; then
            echo "❌ 尚未选择激活模型（缺少 $ACTIVE_CONFIG）。"
            exit 1
          fi
          real_cfg="$(readlink -f "$ACTIVE_CONFIG" 2>/dev/null || echo "$ACTIVE_CONFIG")"
          if [ "''${1:-}" = "edit" ]; then
            exec "''${EDITOR:-nano}" "$real_cfg"
          else
            echo "# ''${real_cfg}"
            cat "$real_cfg"
          fi
          ;;
        test)
          base_url="$(active_base_url)"
          model_id="$(active_model_id)"
          prompt="''${*:-你好，请用一句话介绍一下你自己。}"
          if ! curl -fsS --max-time 2 "''${base_url}/health" >/dev/null 2>&1; then
            echo "❌ 服务未运行，请先执行 ninfer-ctl start"
            exit 1
          fi
          payload="$(jq -nc --arg m "$model_id" --arg p "$prompt" '{
            model: $m,
            messages: [{role: "user", content: $p}],
            max_tokens: 128,
            temperature: 0.7
          }')"
          echo "📨 发送测试请求到 ''${base_url}/v1/chat/completions (model=''${model_id}) ..."
          curl -fsS "''${base_url}/v1/chat/completions" \
            -H "Content-Type: application/json" \
            -d "$payload" | jq .
          ;;
        -h|--help|help)
          usage
          ;;
        *)
          echo "未知命令: $cmd" >&2
          usage
          exit 1
          ;;
      esac
    '';
  };
in
{
  # 放行推理服务端口供局域网设备访问（服务本身默认不开机自启，按需通过 ninfer-ctl 启动）。
  networking.firewall.allowedTCPPorts = [ 8080 ];

  # 用户级推理服务：不设 wantedBy（不开机自启），切到核显后由 ninfer-ctl start 按需拉起。
  systemd.user.services.ninfer = {
    description = "NInfer-all local LLM inference server";
    after = [ "network-online.target" ];
    unitConfig = {
      ConditionPathExists = activeConfig;
    };
    environment = {
      CUDA_DEVICE_ORDER = "PCI_BUS_ID";
    };
    serviceConfig = {
      ExecStart = "${ninfer-all}/bin/ninfer-serve --config ${activeConfig}";
      Restart = "on-failure";
      RestartSec = 3;
      TimeoutStopSec = 15;
      KillSignal = "SIGINT";
    };
  };

  home-manager.sharedModules = [
    {
      home.packages = [
        ninfer-all
        ninferCtl
      ];

      # 解锁 GeForce CUDA 进程的 P0 显存频率（驱动默认将 CUDA 计算锁在 P2 频率）。
      home.file.".nv/nvidia-application-profiles-rc.d/50-ninfer.json".source =
        "${ninfer-all}/share/ninfer-all/nvidia-application-profile.json";
    }
  ];
}
