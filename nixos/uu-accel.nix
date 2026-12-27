# 网易 UU 加速器（Windows PC 客户端，路由模式）+ 独立网络命名空间 uu：只加速放进该空间的 Steam。
#
# 工作原理：
#   * 网络命名空间 uu 通过 macvlan 直接接到 enp6s0，有固定 MAC 和局域网 IP，不经过宿主机路由表、
#     防火墙和 FlClash TUN，局域网里的 Steam Link / VR 端口继续由本空间防火墙放行。
#   * 命名空间 uu 由 xkeyc 拥有的持久化 user namespace（/run/uu-netns/user）创建，因此：
#       - 网易 UU 加速器（uu-accel）：以 xkeyc 无特权进入 userns + netns，仅在该命名空间内拥有
#         CAP_NET_ADMIN（对宿主机零特权），用 WE-Proton 内置 wintun.dll（WINEDLLOVERRIDES=wintun=b）
#         创建虚拟网卡并通过 netlink 写入路由表。
#       - Steam（steam-uu）及跟随进入的 VR 程序（steamvr-netns）：经 /run/wrappers/bin/uu-netns
#         只进 netns（留在宿主 userns、丢弃全部权限），共享同一张路由表，直接吃到加速。
#       - 原来的 Steam 快捷方式在宿主网络里运行，与 uu 空间互不影响；游戏兼容层也不受限。
#
# 两个独立入口：
#   * 「网易 UU 加速器」（命令 uu-accel）：启动 Windows UU 客户端（首次运行自动下载官方安装包）。
#     在 UU 里选择游戏并开启「路由模式」加速即可。托盘图标经轻量 D-Bus 认证桥接入 KDE 系统托盘。
#   * 「Steam（UU 加速）」（命令 steam-uu）：在 uu 空间里启动 Steam。
#
# 注意：
#   * Steam 只能运行一个实例，换快捷方式前要先退出。命名空间里收不到 udevd 广播，手柄可能要在启动前连好。
#   * 从旧版 uuplugin.nix 首次切换到本配置后，因 uu-netns.service 设了 restartIfChanged = false，
#     需先退出 Steam 并执行一次 `sudo systemctl restart uu-netns`（或重启系统）以生成 /run/uu-netns/user。
#   * 加速器数据与日志位于 ~/.local/share/uu-accel/。调试命令：
#       uu-accel shell         # 以命名空间管理员身份打开 shell（可查 ip addr / ip route）
#       uu-accel kill          # 强制结束 UU 前缀并清理残留虚拟网卡
#       uu-accel /path/to.exe  # 在同前缀与命名空间内运行指定安装包/程序
{ config, lib, pkgs, ... }:

let
  weProton = pkgs.callPackage ./packages/we-proton.nix { };

  lan = "enp6s0";
  # 固定 MAC，路由器的 DHCP 租约不变。
  macvlanAddress = "02:75:75:00:00:01";
  # 空间内直连公网 DNS（宿主机 127.0.0.1 的 dnsmasq 和 /run/nscd 在本空间不可用，且会走 FlClash）。
  # DHCP 拿到网关后会为这些 DNS 写直连主机路由，避免加速器的拆分路由把 DNS 查询打进加速节点。
  dnsServers = [ "223.5.5.5" "119.29.29.29" ];

  # Steam 在这个空间里运行时，主机防火墙对它不起作用，Steam Link（含 VR）要的端口得在这里放行：
  # 远程同乐局域网发现 UDP 27031-27036、TCP 27036-27037，vrlink 串流 UDP 10400-10401。
  # 与 vr/steamvr.nix 里主机防火墙开放的端口保持一致。
  steamTcpRanges = [ "27036:27037" ];
  steamUdpRanges = [ "27031:27036" "10400:10401" ];

  uuNetnsCreate = pkgs.runCommandCC "uu-netns-create" { } ''
    mkdir -p $out/bin
    cc -O2 -Wall -Wextra -Werror -o $out/bin/uu-netns-create ${./packages/uu-netns-create.c}
  '';

  uuNetns = pkgs.runCommandCC "uu-netns" { buildInputs = [ pkgs.glibc.static ]; } ''
    mkdir -p $out/bin
    cc -static -O2 -Wall -Wextra -Werror -o $out/bin/uu-netns ${./packages/uu-netns.c}
  '';

  uuNetnsAdmin = pkgs.runCommandCC "uu-netns-admin" { } ''
    mkdir -p $out/bin
    cc -O2 -Wall -Wextra -Werror -o $out/bin/uu-netns-admin ${./packages/uu-netns-admin.c}
  '';

  dbusBridge = pkgs.writeScript "uu-dbus-bridge" ''
    #!${pkgs.python3}/bin/python3
    ${builtins.readFile ./packages/uu-dbus-bridge.py}
  '';

  netnsDns = pkgs.writeScript "uu-netns-dns" ''
    #!${pkgs.python3}/bin/python3
    ${builtins.readFile ./packages/uu-netns-dns.py}
  '';

  cleanupTuns = pkgs.writeShellScript "uu-cleanup-tuns" ''
    ${pkgs.iproute2}/bin/ip -o link show | while IFS=: read -r _ name _; do
      name=''${name#"''${name%%[![:space:]]*}"}
      name=''${name%%@*}
      case "$name" in
        ""|lo|uuwan0) continue ;;
      esac
      ${pkgs.iproute2}/bin/ip link del "$name" 2>/dev/null || true
    done
  '';

  netnsUp = pkgs.writeShellScript "uu-netns-up" ''
    set -eu
    uid=$(id -u xkeyc)
    gid=$(id -g xkeyc)

    ${uuNetnsCreate}/bin/uu-netns-create "$uid" "$gid" /run/uu-netns/user /run/netns/uu
    ip link add link ${lan} name uuwan0 netns uu address ${macvlanAddress} type macvlan mode bridge

    ns() { ip netns exec uu "$@"; }
    ns ip link set lo up
    # 只走 IPv4，避免游戏的 IPv6 流量绕过加速器路由。
    ns sysctl -q -w net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1

    # 主机防火墙管不到这个空间：
    #   * uuwan0（局域网口）默认 DROP，只放行回包、DHCP 以及 uu-netns-firewall 指定的端口；
    #   * 非 uuwan0 接口（lo 及加速器创建的 wintun 虚拟网卡）放行入站包，确保隧道回包与 P2P/UDP 畅通。
    ns iptables -w -A INPUT -i lo -j ACCEPT
    ns iptables -w -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    ns iptables -w -A INPUT -p udp --sport 67 --dport 68 -j ACCEPT
    ns iptables -w -A INPUT ! -i uuwan0 -j ACCEPT
    ns iptables -w -P INPUT DROP
    ns iptables -w -P FORWARD DROP
  '';

  netnsDown = pkgs.writeShellScript "uu-netns-down" ''
    ip netns del uu 2>/dev/null || true
    umount -l /run/uu-netns/user 2>/dev/null || true
    rm -f /run/uu-netns/user
  '';

  # 放行端口的规则放在自己的链 uu-ports 里，单独一个服务维护：改了端口 switch 时只重跑这个服务，
  # 清空重填这条链，不用重建命名空间（uu-netns 不随配置重启）。
  netnsFirewall = pkgs.writeShellScript "uu-netns-firewall" ''
    set -eu
    ns() { ip netns exec uu "$@"; }
    ns iptables -w -N uu-ports 2>/dev/null || ns iptables -w -F uu-ports
    ns iptables -w -C INPUT -j uu-ports 2>/dev/null || ns iptables -w -A INPUT -j uu-ports
    for ports in ${toString steamTcpRanges}; do
      ns iptables -w -A uu-ports -i uuwan0 -p tcp --dport "$ports" -j ACCEPT
    done
    for ports in ${toString steamUdpRanges}; do
      ns iptables -w -A uu-ports -i uuwan0 -p udp --dport "$ports" -j ACCEPT
    done
  '';

  dhcpScript = pkgs.writeShellScript "uu-netns-dhcp-event" ''
    pin_dns() {
      gw="$1"
      [ -n "$gw" ] || return 0
      for dns in ${toString dnsServers}; do
        ip route replace "$dns/32" via "$gw" dev "$interface"
      done
    }

    case "$1" in
      deconfig)
        ip addr flush dev "$interface"
        ip link set "$interface" up
        ;;
      bound)
        ip addr flush dev "$interface"
        ip addr add "$ip/$mask" dev "$interface"
        gw="''${router%% *}"
        ip route replace default via "$gw" dev "$interface"
        pin_dns "$gw"
        ;;
      renew)
        ip addr replace "$ip/$mask" dev "$interface"
        gw="''${router%% *}"
        ip route replace default via "$gw" dev "$interface"
        pin_dns "$gw"
        ;;
    esac
  '';

  # 中文字体与 192 DPI（双 4K 200% 缩放）。
  fonts = [
    "${pkgs.noto-fonts-cjk-sans-static}/share/fonts/opentype/noto-cjk/NotoSansCJK-Regular.ttc"
    "${pkgs.noto-fonts-cjk-sans-static}/share/fonts/opentype/noto-cjk/NotoSansCJK-Bold.ttc"
    "${pkgs.wqy_microhei}/share/fonts/truetype/wqy-microhei.ttc"
  ];

  prefixRegText = pkgs.writeText "uu-accel-prefix-utf8.reg" (
    let
      replaced = [
        "Microsoft YaHei" "Microsoft YaHei UI" "微软雅黑"
        "SimSun" "NSimSun" "宋体" "新宋体"
        "SimHei" "黑体" "DengXian" "等线"
        "PMingLiU" "MingLiU" "Microsoft JhengHei" "MS UI Gothic"
      ];
      linked = [
        "Tahoma" "Segoe UI" "Microsoft Sans Serif"
        "MS Shell Dlg" "MS Shell Dlg 2" "Arial" "Lucida Sans Unicode"
      ];
      # REG_MULTI_SZ：NotoSansCJK-Regular.ttc,Noto Sans CJK SC \0 wqy-microhei.ttc,WenQuanYi Micro Hei \0\0
      link = "hex(7):4e,00,6f,00,74,00,6f,00,53,00,61,00,6e,00,73,00,43,00,4a,00,4b,00,2d,00,52,00,65,00,67,00,75,00,6c,00,61,00,72,00,2e,00,74,00,74,00,63,00,2c,00,4e,00,6f,00,74,00,6f,00,20,00,53,00,61,00,6e,00,73,00,20,00,43,00,4a,00,4b,00,20,00,53,00,43,00,00,00,77,00,71,00,79,00,2d,00,6d,00,69,00,63,00,72,00,6f,00,68,00,65,00,69,00,2e,00,74,00,74,00,63,00,2c,00,57,00,65,00,6e,00,51,00,75,00,61,00,6e,00,59,00,69,00,20,00,4d,00,69,00,63,00,72,00,6f,00,20,00,48,00,65,00,69,00,00,00,00,00";
      line = s: s + "\r\n";
    in
    lib.concatMapStrings line (
      [ "Windows Registry Editor Version 5.00" "" "[HKEY_CURRENT_USER\\Software\\Wine\\Fonts\\Replacements]" ]
      ++ map (f: ''"${f}"="Noto Sans CJK SC"'') replaced
      ++ [ "" "[HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Windows NT\\CurrentVersion\\FontLink\\SystemLink]" ]
      ++ map (f: ''"${f}"=${link}'') linked
      ++ [
        ""
        "[HKEY_CURRENT_USER\\Control Panel\\Desktop]"
        ''"FontSmoothing"="2"''
        ''"FontSmoothingType"=dword:00000002''
        ''"FontSmoothingGamma"=dword:00000578''
        ''"FontSmoothingOrientation"=dword:00000001''
        ''"LogPixels"=dword:000000c0''
        ""
        "[HKEY_CURRENT_USER\\Software\\Wine\\Fonts]"
        ''"LogPixels"=dword:000000c0''
        ""
      ]
    )
  );

  prefixReg = pkgs.runCommand "uu-accel-prefix.reg" { nativeBuildInputs = [ pkgs.glibc.bin ]; } ''
    { printf '\xff\xfe'; iconv -f UTF-8 -t UTF-16LE ${prefixRegText}; } > $out
  '';

  netnsRun = "/run/wrappers/bin/uu-netns";
  # 共享 /tmp（关闭 privateTmp），让同前缀的多次 uu-accel 调用（二次点快捷方式唤醒窗口、
  # uu-accel kill 等）能看到同一个 wineserver socket，不会重复拉起多个 wineserver 互相抢前缀。
  uuSteamRun = config.programs.steam.package.run.override { privateTmp = false; };

  # 短命令用（前缀初始化、导入注册表）：命令退出后立刻 wineserver -k。
  protonRunAndReap = pkgs.writeShellScript "uu-proton-run-and-reap" ''
    set +e
    ${weProton}/proton "$@"
    rc=$?
    WINEPREFIX="$STEAM_COMPAT_DATA_PATH/pfx" ${weProton}/files/bin/wineserver -k 2>/dev/null || true
    exit "$rc"
  '';

  # 主会话与安装器用：uu_launcher.exe 启动 uu.exe 后会立即退出，uu.exe 触发在线热更新时也会
  # 拉起 AppData\Roaming\Netease\UU\update\...\update.exe 后自行退出（exit 0）。
  # 若此时立刻 wineserver -k，会直接杀死 update.exe / 新拉起的 uu.exe，表现为每次启动几秒后闪退。
  # 这里在首个进程退出后继续等待前缀内所有 UU 主进程与更新进程结束（连续 3 秒为空），
  # 再执行 wineserver -k 清理脱离主进程后可能吃满 CPU 的 uu_cloudsyn.exe 等残留。
  protonRunUuSession = pkgs.writeShellScript "uu-proton-run-session" ''
    set +e
    reap() {
      WINEPREFIX="$STEAM_COMPAT_DATA_PATH/pfx" ${weProton}/files/bin/wineserver -k 2>/dev/null || true
    }
    trap 'reap; exit 143' TERM
    trap 'reap; exit 130' INT
    trap 'reap; exit 129' HUP

    ${weProton}/proton "$@"
    rc=$?

    has_uu_alive() {
      local pfx="$STEAM_COMPAT_DATA_PATH/pfx"
      local envf pid exe first second target
      for envf in /proc/[0-9]*/environ; do
        pid=''${envf#/proc/}
        pid=''${pid%/environ}
        [ "$pid" = "$$" ] && continue
        exe=$(${pkgs.coreutils}/bin/readlink "/proc/$pid/exe" 2>/dev/null || true)
        case "$exe" in
          */wine|*/wine64|*/wine-preloader|*/wine64-preloader) ;;
          *) continue ;;
        esac
        ${pkgs.gnugrep}/bin/grep -azq -F -x \
          -e "STEAM_COMPAT_DATA_PATH=$STEAM_COMPAT_DATA_PATH" \
          -e "WINEPREFIX=$pfx" "$envf" 2>/dev/null || continue
        first=""
        second=""
        {
          IFS= read -r -d "" first || true
          IFS= read -r -d "" second || true
        } < "/proc/$pid/cmdline" 2>/dev/null || continue
        case "$first" in
          /*) target="$second" ;;
          *) target="$first" ;;
        esac
        [ -n "$target" ] || continue
        target="''${target#\"}"
        target="''${target%%\"*}"
        if printf '%s\n' "$target" | ${pkgs.gnugrep}/bin/grep -qiE '(^|[\\/])(uu|uu_launcher|update|uu[-_]?setup[^\\/"[:space:]]*)\.exe($|[[:space:]])|[\\/](netease[\\/]uu[\\/]update|uu_install)[\\/][^\\/"[:space:]]+\.exe($|[[:space:]])'; then
          return 0
        fi
      done
      return 1
    }

    idle=0
    while [ "$idle" -lt 3 ]; do
      if has_uu_alive; then
        idle=0
      else
        idle=$((idle + 1))
      fi
      ${pkgs.coreutils}/bin/sleep 1
    done

    reap
    exit "$rc"
  '';

  # 入口一：在 uu 命名空间里启动原生 Steam（独立入口，不强绑定加速器启停顺序）。
  steamUu = pkgs.writeShellApplication {
    name = "steam-uu";
    runtimeInputs = with pkgs; [ bubblewrap coreutils findutils gawk iproute2 libnotify nssTools openssl procps ];
    inheritPath = true;
    text = ''
      fail() {
        echo "steam-uu: $1" >&2
        notify-send -a steam-uu -i steam "Steam（UU 加速）" "$1" || true
        exit 1
      }

      [ -e /run/netns/uu ] || fail "网络命名空间 uu 不存在，见 systemctl status uu-netns。"

      want="net:[$(stat -L -c %i /run/netns/uu)]"
      for pid in $(pgrep -x -u "$UID" steam || true); do
        [ "$(readlink "/proc/$pid/ns/net")" = "$want" ] || fail "Steam 正在 uu 空间外运行，请先退出 Steam。"
      done

      # 等 DHCP 拿到地址，否则 Steam 一启动就进入离线状态。
      for _ in $(seq 15); do
        [ -n "$(${netnsRun} ip -4 route show default)" ] && break
        sleep 1
      done
      [ -n "$(${netnsRun} ip -4 route show default)" ] || fail "uu 空间没拿到 IP，见 journalctl -u uu-netns-dhcp。"

      # 宿主机若开启了系统代理（例如 FlClash 写入 ~/.config/kioslaverc 的 127.0.0.1:7890），
      # uu 空间内的 127.0.0.1 没有代理，Steam 内置 CEF（steamwebhelper）读到后会立刻报网络错误。
      # Chromium 检测到 auto_proxy="" 会强制直连并跳过 kioslaverc；同时屏蔽常见代理变量。
      export auto_proxy="" AUTO_PROXY=""
      export http_proxy="" https_proxy="" all_proxy=""
      export HTTP_PROXY="" HTTPS_PROXY="" ALL_PROXY=""
      export no_proxy="*" NO_PROXY="*"

      # UU 的 Steam 商店加速会在本地对 *.akamai.steamstatic.com / *.fastly.steamstatic.com
      # 用自带的 uu_ca.cer（O=UU Game Booster CA）签发证书（CN=R11）；该证书在 Wine 里只装进了
      # Windows 注册表，Linux 侧 steamwebhelper（Chromium）不信任用户 NSS 根锚点会报 net_error -202。
      # 这里仅在 steam-uu 自己的 bwrap 挂载空间里：
      #   1) 挂载隔离 NSS 库到 ~/.pki/nssdb；
      #   2) 用包装脚本覆盖 steamwebhelper_sniper_wrap.sh，仅对 UU 的两个 SPKI 公钥哈希放行校验。
      # 不改磁盘上的 Steam 文件，也不影响普通 Steam、宿主机和浏览器。
      data="''${XDG_DATA_HOME:-$HOME/.local/share}/uu-accel"
      uu_ca=$(find "$data/compatdata/pfx/drive_c/Program Files (x86)/Netease/UU" \
                   "$data/compatdata/pfx/drive_c/Program Files/Netease/UU" \
                   -maxdepth 3 -type f -iname 'uu_ca.cer' 2>/dev/null | sort -V | tail -n 1 || true)
      if [ -n "$uu_ca" ]; then
        nssdb="$data/steam-nssdb"
        stamp="$nssdb/.uu-ca.sha256"
        hash=$(sha256sum "$uu_ca" | awk '{print $1}')
        if [ ! -f "$stamp" ] || [ "$(cat "$stamp" 2>/dev/null || true)" != "$hash" ]; then
          rm -rf "$nssdb"
          mkdir -p "$nssdb"
          chmod 700 "$nssdb"
          if [ -d "$HOME/.pki/nssdb" ]; then
            cp -a "$HOME/.pki/nssdb/." "$nssdb/" 2>/dev/null || true
          fi
          [ -f "$nssdb/cert9.db" ] || certutil -N -d "sql:$nssdb" --empty-password >/dev/null
          certutil -D -d "sql:$nssdb" -n "UU Game Booster CA" >/dev/null 2>&1 || true
          certutil -A -d "sql:$nssdb" -n "UU Game Booster CA" -t "C,," -i "$uu_ca"
          printf '%s\n' "$hash" > "$stamp"
        fi

        uu_ca_spki=$(openssl x509 -inform DER -in "$uu_ca" -pubkey -noout \
          | openssl pkey -pubin -outform der \
          | openssl dgst -sha256 -binary \
          | base64)
        # UU local_proxy 给 *.steamstatic.com 签发的 CN=R11（2024-2034）固定叶证书 SPKI。
        spki_list="$uu_ca_spki,OeV60AHkMin5oET8gt75HfYL2LJ6ifzxTJR45/KRAqs="

        # 通过 STEAM_RUNTIME_STEAMRT 入口垫片向 steamwebhelper 追加 SPKI 白名单参数，
        # 不覆盖 ~/.local/share/Steam 下的任何文件，避免触发 Steam 启动器的文件校验/循环更新。
        real_rt="$HOME/.local/share/Steam/steamrt64/pv-runtime/steam-runtime-steamrt"
        if [ -x "$real_rt/_v2-entry-point" ]; then
          shim_dir="$data/pv-shim"
          mkdir -p "$shim_dir"
          cat > "$shim_dir/_v2-entry-point" <<EOF
#!/bin/bash
real="$real_rt/_v2-entry-point"
if [ "\''${1:-}" = "--" ] && [ -n "\''${2:-}" ]; then
  sep="\$1"; wrap="\$2"; shift 2
  exec "\$real" "\$sep" "\$wrap" "--ignore-certificate-errors-spki-list=$spki_list" "\$@"
fi
exec "\$real" "\$@"
EOF
          chmod 755 "$shim_dir/_v2-entry-point"
          export STEAM_RUNTIME_STEAMRT="$shim_dir"
        fi

        mkdir -p "$HOME/.pki/nssdb"
        exec ${netnsRun} bwrap --dev-bind / / --bind "$nssdb" "$HOME/.pki/nssdb" -- steam "$@"
      fi

      exec ${netnsRun} steam "$@"
    '';
  };

  # UU 缺少 Windows 内核驱动 uunetfilter.sys 做 DNS 劫持时，*.fastly.steamstatic.com 会解析到
  # 真实 Fastly IP（如 146.75.115.52 / 199.232.163.52）而错过 UU 下发的 .3 静态 /32 路由。
  # 此轻量守护随主会话在 uu 空间内运行：检测到 UU 虚拟网卡建立后，通过空间内缓存 DNS（uu-netns-dns）
  # 解析这些 Fastly 域名，把它们补进 dev UU（UU 停止加速删除网卡时，内核自动清理这些路由）。
  fastlyRouteWatch = pkgs.writeShellScript "uu-fastly-route-watch" ''
    last_idx=""
    while true; do
      idx=$(${pkgs.iproute2}/bin/ip -o link show dev UU 2>/dev/null | ${pkgs.gawk}/bin/awk -F: '{print $1}' || true)
      if [ -n "$idx" ] && [ "$idx" != "$last_idx" ]; then
        sleep 2
        if ${pkgs.iproute2}/bin/ip -4 addr show dev UU 2>/dev/null | ${pkgs.gnugrep}/bin/grep -q 'inet '; then
          for host in \
            shared.fastly.steamstatic.com \
            store.fastly.steamstatic.com \
            video.fastly.steamstatic.com \
            clan.fastly.steamstatic.com \
            avatars.fastly.steamstatic.com \
            community.fastly.steamstatic.com; do
            for ip in $(${pkgs.glibc.bin}/bin/getent ahostsv4 "$host" 2>/dev/null | ${pkgs.gawk}/bin/awk '{print $1}' | ${pkgs.coreutils}/bin/sort -u); do
              ${pkgs.iproute2}/bin/ip route replace "$ip/32" via 172.19.84.1 dev UU metric 200 2>/dev/null || true
            done
          done
          last_idx="$idx"
        fi
      elif [ -z "$idx" ]; then
        last_idx=""
      fi
      sleep 2
    done
  '';

  # 入口二：在 uu 命名空间里通过 WE-Proton 启动 Windows 网易 UU 加速器（路由模式）。
  uuAccel = pkgs.writeShellApplication {
    name = "uu-accel";
    runtimeInputs = with pkgs; [ coreutils curl findutils gnugrep iproute2 libnotify util-linux ];
    text = ''
      data="''${XDG_DATA_HOME:-$HOME/.local/share}/uu-accel"
      compat="$data/compatdata"
      pfx="$compat/pfx"
      logs="$data/logs"
      downloads="$data/downloads"
      mkdir -p "$compat" "$logs" "$downloads"

      notify() {
        notify-send -a uu-accel -i network-vpn "网易 UU 加速器" "$1" || true
      }

      fail() {
        echo "uu-accel: $1" >&2
        notify "$1"
        exit 1
      }

      [ -e /run/netns/uu ] || fail "网络命名空间 uu 不存在，见 systemctl status uu-netns。"
      [ -e /run/uu-netns/user ] || fail "缺少 /run/uu-netns/user：请退出 Steam 后执行 sudo systemctl restart uu-netns（或重启系统）。"

      cleanup_tuns() {
        ${uuNetnsAdmin}/bin/uu-netns-admin ${cleanupTuns} || true
      }

      if [ "''${1:-}" = "shell" ]; then
        shift
        exec ${uuNetnsAdmin}/bin/uu-netns-admin "''${SHELL:-/bin/sh}" "$@"
      fi

      # 等 DHCP 拿到默认路由。
      for _ in $(seq 15); do
        [ -n "$(${uuNetnsAdmin}/bin/uu-netns-admin ip -4 route show default)" ] && break
        sleep 1
      done
      [ -n "$(${uuNetnsAdmin}/bin/uu-netns-admin ip -4 route show default)" ] || fail "uu 空间没拿到 IP，见 journalctl -u uu-netns-dhcp。"

      export STEAM_COMPAT_CLIENT_INSTALL_PATH="''${STEAM_COMPAT_CLIENT_INSTALL_PATH:-$HOME/.local/share/Steam}"
      export STEAM_COMPAT_DATA_PATH="$compat"
      export SteamAppId="0"
      export SteamGameId="0"
      export UMU_ID="uu-accel"
      export UMU_USE_STEAM="0"
      export PROTON_USE_WOW64="''${PROTON_USE_WOW64:-1}"
      export PROTON_USE_XALIA="0"
      export XR_RUNTIME_JSON="$data/no-openxr-runtime.json"
      # 强制使用 WE-Proton 内置 wintun.dll，绕过加速器自带的 Windows 驱动。
      export WINEDLLOVERRIDES="''${WINEDLLOVERRIDES:+$WINEDLLOVERRIDES;}wintun=b"

      runtime="$STEAM_COMPAT_CLIENT_INSTALL_PATH/steamapps/common/SteamLinuxRuntime_4/_v2-entry-point"

      proton_in_ns() {
        local runner="$1"
        local verb="$2"
        shift 2
        if [ -x "$runtime" ]; then
          UU_DNS_INJECT=1 ${uuNetnsAdmin}/bin/uu-netns-admin ${dbusBridge} \
            ${uuSteamRun}/bin/steam-run "$runtime" --verb="$verb" -- \
            "$runner" "$verb" "$@"
        else
          echo "uu-accel: 未找到 SteamLinuxRuntime_4（$runtime），直接通过 steam-run 运行" >&2
          UU_DNS_INJECT=1 ${uuNetnsAdmin}/bin/uu-netns-admin ${dbusBridge} \
            ${uuSteamRun}/bin/steam-run "$runner" "$verb" "$@"
        fi
      }

      if [ "''${1:-}" = "kill" ]; then
        ${uuNetnsAdmin}/bin/uu-netns-admin ${uuSteamRun}/bin/steam-run \
          env WINEPREFIX="$pfx" ${weProton}/files/bin/wineserver -k 2>/dev/null || true
        # 同时兜底清理旧容器或脱离 wineserver 的残留进程（如 uu_cloudsyn.exe）。
        for envf in /proc/[0-9]*/environ; do
          pid=''${envf#/proc/}
          pid=''${pid%/environ}
          [ "$pid" = "$$" ] && continue
          if grep -azq "^STEAM_COMPAT_DATA_PATH=$compat$" "$envf" 2>/dev/null; then
            kill -TERM "$pid" 2>/dev/null || true
          fi
        done
        sleep 0.5
        for envf in /proc/[0-9]*/environ; do
          pid=''${envf#/proc/}
          pid=''${pid%/environ}
          [ "$pid" = "$$" ] && continue
          if grep -azq "^STEAM_COMPAT_DATA_PATH=$compat$" "$envf" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null || true
          fi
        done
        cleanup_tuns
        exit 0
      fi

      ensure_prefix_setup() {
        local stamp="$pfx/.uu-accel-fonts-v1"
        [ -f "$stamp" ] && return 0

        if [ ! -d "$pfx/drive_c/windows/Fonts" ]; then
          proton_in_ns ${protonRunAndReap} run cmd /c exit >>"$logfile" 2>&1 || true
        fi
        mkdir -p "$pfx/drive_c/windows/Fonts"
        install -Dm644 -t "$pfx/drive_c/windows/Fonts" ${lib.escapeShellArgs fonts}
        cp ${prefixReg} "$pfx/drive_c/uu-accel-prefix.reg"
        proton_in_ns ${protonRunAndReap} run regedit /S 'C:\uu-accel-prefix.reg' >>"$logfile" 2>&1 || true
        rm -f "$pfx/drive_c/uu-accel-prefix.reg"
        touch "$stamp"
      }

      find_uu_exe() {
        local candidate
        for candidate in \
          "$pfx/drive_c/Program Files (x86)/Netease/UU/uu_launcher.exe" \
          "$pfx/drive_c/Program Files/Netease/UU/uu_launcher.exe" \
          "$pfx/drive_c/Program Files (x86)/Netease/UU/uu.exe" \
          "$pfx/drive_c/Program Files/Netease/UU/uu.exe" \
          "$pfx/drive_c/Program Files (x86)/UU/uu.exe"; do
          if [ -f "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
          fi
        done
        if [ -d "$pfx/drive_c" ]; then
          find "$pfx/drive_c" -maxdepth 5 -type f -iname 'uu.exe' 2>/dev/null | sort -V | tail -n 1
        fi
      }

      to_win_path() {
        local rel="''${1#"$pfx/drive_c/"}"
        printf 'C:\\%s\n' "''${rel//\//\\}"
      }

      # 每次启动记一份日志（latest.log 指向最新一次），保留最近 10 份。
      logfile="$logs/$(date +%Y%m%d-%H%M%S).log"
      ln -sfn "$logfile" "$logs/latest.log"
      find "$logs" -mindepth 1 -maxdepth 1 -type f -name '20*.log' | sort | head -n -10 | xargs -r rm -f

      # 主实例持有锁并在启动前/退出后清理异常残留的 TUN 网卡；
      # 已在运行时再次点击快捷方式直接唤醒已有窗口，不动活动网卡。
      exec 9>"$data/session.lock"
      is_primary=0
      watch_pid=""
      cleanup_primary() {
        [ -n "$watch_pid" ] && kill "$watch_pid" 2>/dev/null || true
        cleanup_tuns
      }
      if flock -n 9; then
        is_primary=1
        cleanup_tuns
        ${uuNetnsAdmin}/bin/uu-netns-admin ${fastlyRouteWatch} &
        watch_pid=$!
        trap 'cleanup_primary' EXIT
      fi

      ensure_prefix_setup

      if [ "''${1:-}" = "run" ]; then
        shift
        [ "$#" -gt 0 ] || fail "用法: uu-accel run <Windows 程序> [参数...]"
        proton_in_ns ${weProton}/proton run "$@" >>"$logfile" 2>&1
        exit $?
      fi

      if [ "$#" -gt 0 ] && [ -f "$1" ]; then
        target="$1"
        shift
        mkdir -p "$pfx/drive_c/uu-accel-tmp"
        base=$(basename "$target")
        cp "$target" "$pfx/drive_c/uu-accel-tmp/$base"
        rc=0
        proton_in_ns ${protonRunUuSession} run "C:\\uu-accel-tmp\\$base" "$@" >>"$logfile" 2>&1 || rc=$?
        rm -f "$pfx/drive_c/uu-accel-tmp/$base"
        exit "$rc"
      fi

      uu_exe=$(find_uu_exe || true)
      if [ -z "$uu_exe" ]; then
        notify "首次运行，正在下载网易 UU 官方 Windows 安装包…"
        page=$(${uuNetnsAdmin}/bin/uu-netns-admin curl -fsSL -A "Mozilla/5.0" "https://adl.netease.com/d/g/uu/c/gw?type=pc" || true)
        url=$(printf '%s\n' "$page" | grep -Eo "https?://[^\"' <>]+\.exe(\?[^\"' <>]+)?" | head -n 1 || true)
        [ -n "$url" ] || fail "无法获取 UU 安装包地址，请手动下载后执行: uu-accel /path/to/UU.exe"

        filename=$(basename "''${url%%\?*}")
        installer="$downloads/$filename"
        if [ ! -s "$installer" ]; then
          ${uuNetnsAdmin}/bin/uu-netns-admin curl -fL --retry 2 -A "Mozilla/5.0" -o "$installer.part" "$url" >>"$logfile" 2>&1 \
            || fail "下载 UU 安装包失败（$filename），见 $logfile"
          mv "$installer.part" "$installer"
        fi

        cp "$installer" "$pfx/drive_c/UU-Setup.exe"
        notify "安装包已就绪，请在弹出的安装界面中完成安装。"
        rc=0
        proton_in_ns ${protonRunUuSession} run 'C:\UU-Setup.exe' >>"$logfile" 2>&1 || rc=$?
        rm -f "$pfx/drive_c/UU-Setup.exe"
        exit "$rc"
      fi

      cd "$(dirname "$uu_exe")"
      win_exe=$(to_win_path "$uu_exe")
      if [ "$is_primary" -eq 1 ]; then
        proton_in_ns ${protonRunUuSession} run "$win_exe" "$@" >>"$logfile" 2>&1
      else
        proton_in_ns ${weProton}/proton run "$win_exe" "$@" >>"$logfile" 2>&1 || true
      fi
    '';
  };
in
{
  environment.systemPackages = [
    steamUu
    uuAccel
    (pkgs.makeDesktopItem {
      name = "steam-uu";
      desktopName = "Steam（UU 加速）";
      comment = "在独立网络命名空间 uu 里运行 Steam，共享 UU 加速器路由";
      exec = "steam-uu %U";
      icon = "steam";
      categories = [ "Game" ];
    })
    (pkgs.makeDesktopItem {
      name = "uu-accel";
      desktopName = "网易 UU 加速器";
      comment = "通过 WE-Proton（wintun 路由模式）在 uu 网络命名空间内运行";
      exec = "uu-accel";
      icon = "network-vpn";
      categories = [ "Network" "Game" ];
    })
  ];

  # 指向 uu 空间内专属的 uu-netns-dns，与宿主机 dnsmasq / FlClash 完全隔离：
  #   * resolv.conf（127.0.0.1）：给 Steam / RSI Launcher / 游戏，返回纯净真实 DNS 并被动学习新 IP；
  #   * resolv-uu.conf（127.0.0.2）：仅通过 UU_DNS_INJECT=1 挂给 uu.exe，在预解析锚点域名时附带
  #     同游戏相关域名及被动学到的动态 CDN IP，弥补 Wine 下缺少内核驱动 uunetfilter.sys 的缺陷。
  environment.etc."netns/uu/resolv.conf".text = ''
    nameserver 127.0.0.1
  '';
  environment.etc."netns/uu/resolv-uu.conf".text = ''
    nameserver 127.0.0.2
  '';

  systemd.services.uu-netns = {
    description = "User-owned macvlan network namespace shared by UU and Steam";
    bindsTo = [ "sys-subsystem-net-devices-${lan}.device" ];
    # 开机时等 NetworkManager 启用 ${lan}，再在它上面建 macvlan。
    wants = [ "network-online.target" ];
    after = [ "sys-subsystem-net-devices-${lan}.device" "network-online.target" ];
    path = with pkgs; [ coreutils iproute2 iptables procps util-linux ];
    # 重建命名空间后，运行中的 Steam / UU 会留在旧空间里。
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = netnsUp;
      ExecStop = netnsDown;
    };
  };

  systemd.services.uu-netns-firewall = {
    description = "Open ports in the UU network namespace";
    bindsTo = [ "uu-netns.service" ];
    partOf = [ "uu-netns.service" ];
    after = [ "uu-netns.service" ];
    wantedBy = [ "uu-netns.service" "multi-user.target" ];
    path = with pkgs; [ iproute2 iptables ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = netnsFirewall;
    };
  };

  systemd.services.uu-netns-dhcp = {
    description = "DHCP client of the UU network namespace";
    wantedBy = [ "multi-user.target" ];
    bindsTo = [ "uu-netns.service" ];
    after = [ "uu-netns.service" ];
    path = [ pkgs.iproute2 ];
    serviceConfig = {
      NetworkNamespacePath = "/run/netns/uu";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      PrivateDevices = true;
      CapabilityBoundingSet = [ "CAP_NET_ADMIN" "CAP_NET_RAW" "CAP_NET_BIND_SERVICE" ];
      ExecStart = "${pkgs.busybox}/bin/udhcpc -f -i uuwan0 -s ${dhcpScript}";
      Restart = "always";
      RestartSec = 5;
    };
  };

  # uu 空间内专属双端缓存 DNS：上游直连公网 DNS（由 DHCP 写直连路由经 uuwan0 出去），
  # 强制最少缓存 1 小时保证 uu.exe 写入的 /32 路由与客户端解析一致；同时在 127.0.0.1 被动记录
  # 游戏/启动器解析到的动态 CDN IP，并在 127.0.0.2 向 uu.exe 的锚点域名查询附加这些 IP。
  systemd.services.uu-netns-dns = {
    description = "Dual-endpoint caching DNS resolver for the UU network namespace";
    wantedBy = [ "multi-user.target" ];
    bindsTo = [ "uu-netns.service" ];
    after = [ "uu-netns.service" "uu-netns-dhcp.service" ];
    serviceConfig = {
      NetworkNamespacePath = "/run/netns/uu";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      PrivateDevices = true;
      DynamicUser = true;
      StateDirectory = "uu-netns-dns";
      AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
      CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
      ExecStart = lib.concatStringsSep " " ([
        "${netnsDns}"
        "--client-ip=127.0.0.1"
        "--inject-ip=127.0.0.2"
        "--port=53"
        "--min-cache-ttl=3600"
        "--state-file=/var/lib/uu-netns-dns/learned.json"
      ] ++ map (s: "--server=${s}") dnsServers);
      Restart = "always";
      RestartSec = 5;
    };
  };

  security.wrappers.uu-netns = {
    source = "${uuNetns}/bin/uu-netns";
    capabilities = "cap_sys_admin+ep";
    owner = "root";
    group = config.users.users.xkeyc.group;
    permissions = "u+rx,g+x";
  };

  boot.kernelModules = [ "macvlan" "tun" ];
}
