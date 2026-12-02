# qBittorrent Enhanced Edition，运行在网络命名空间 qbit 里，不经过 FlClash TUN。
#
# 这个空间用 macvlan 直接接到 enp6s0，有自己的 MAC 和局域网 IP（路由器 DHCP 分配），
# 不经过主机的路由表、策略路由和防火墙，所以 TUN 管不到它。主机和这个空间之间不能互相访问
# （macvlan 的限制），所以不开 WebUI。
#
# DNS 也不走主机：主机的 127.0.0.1（dnsmasq）和 nscd 都在主机网络里，最后会进 FlClash。
# 启动器 qbit-netns 会在新的挂载空间里换掉 /etc/resolv.conf、盖住 /run/nscd（见 packages/qbit-netns.c）。
#
# 只能从「qBittorrent Enhanced Edition」快捷方式或 qbittorrent 命令启动，磁力链接也交给它。
# 监听端口固定为 btPort，第一次启动时写进配置；在设置里改了端口，要同步改这里，否则连入会被挡掉。
# 端口映射靠 qBittorrent 自己的 UPnP / NAT-PMP（默认开启），路由器会映射到这个空间的 IP。
{ config, pkgs, ... }:

let
  qbittorrent = pkgs.callPackage ./packages/qbittorrent-enhanced.nix { };

  lan = "enp6s0";
  # 固定 MAC，路由器的 DHCP 租约不变。
  macvlanAddress = "02:71:62:00:00:01";
  btPort = 46881;
  savePath = "/mnt/data/Downloads/qbit";

  netnsUp = pkgs.writeShellScript "qbit-netns-up" ''
    set -eu
    ip netns del qbit 2>/dev/null || true
    ip netns add qbit
    ip link add link ${lan} name qbitwan0 netns qbit address ${macvlanAddress} type macvlan mode bridge

    ns() { ip netns exec qbit "$@"; }
    ns ip link set lo up
    # 局域网没有公网 IPv6（只有 ULA），关掉免得 qBittorrent 去连不通的 v6 地址。
    ns sysctl -q -w net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1

    # 主机防火墙管不到这个空间，这里只放行回包和 DHCP，端口由 qbit-netns-firewall 放行。
    ns iptables -w -A INPUT -i lo -j ACCEPT
    ns iptables -w -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    ns iptables -w -A INPUT -p udp --sport 67 --dport 68 -j ACCEPT
    ns iptables -w -P INPUT DROP
    ns iptables -w -P FORWARD DROP
  '';

  # 端口规则放在自己的链 qbit-ports 里，单独一个服务维护：改了端口 switch 时只重跑这个服务，
  # 不用重建命名空间（qbit-netns 不随配置重启，否则运行中的 qBittorrent 会断网）。
  netnsFirewall = pkgs.writeShellScript "qbit-netns-firewall" ''
    set -eu
    ns() { ip netns exec qbit "$@"; }
    ns iptables -w -N qbit-ports 2>/dev/null || ns iptables -w -F qbit-ports
    ns iptables -w -C INPUT -j qbit-ports 2>/dev/null || ns iptables -w -A INPUT -j qbit-ports
    # BT 连入（TCP）和 uTP / DHT（UDP）。
    ns iptables -w -A qbit-ports -i qbitwan0 -p tcp --dport ${toString btPort} -j ACCEPT
    ns iptables -w -A qbit-ports -i qbitwan0 -p udp --dport ${toString btPort} -j ACCEPT
    # UPnP 的 SSDP 发往组播地址，路由器的单播回复 conntrack 认不出来。
    ns iptables -w -A qbit-ports -i qbitwan0 -p udp --sport 1900 -j ACCEPT
    # 本地资源发现（LSD）的组播。
    ns iptables -w -A qbit-ports -i qbitwan0 -p udp --dport 6771 -j ACCEPT
  '';

  dhcpScript = pkgs.writeShellScript "qbit-netns-dhcp-event" ''
    case "$1" in
      deconfig)
        ip addr flush dev "$interface"
        ip link set "$interface" up
        ;;
      bound)
        ip addr flush dev "$interface"
        ip addr add "$ip/$mask" dev "$interface"
        ip route replace default via "''${router%% *}" dev "$interface"
        ;;
      renew)
        ip addr replace "$ip/$mask" dev "$interface"
        ip route replace default via "''${router%% *}" dev "$interface"
        ;;
    esac
  '';

  qbitNetns = pkgs.runCommandCC "qbit-netns" { buildInputs = [ pkgs.glibc.static ]; } ''
    mkdir -p $out/bin
    cc -static -O2 -Wall -Wextra -Werror -o $out/bin/qbit-netns ${./packages/qbit-netns.c}
  '';

  netnsRun = "/run/wrappers/bin/qbit-netns";

  # 第一次启动前写入的配置；之后 qBittorrent 自己管理这个文件。
  initialConfig = pkgs.writeText "qBittorrent.conf" ''
    [BitTorrent]
    Session\DefaultSavePath=${savePath}
    Session\Port=${toString btPort}
  '';

  launcher = pkgs.writeShellApplication {
    name = "qbittorrent";
    runtimeInputs = with pkgs; [ coreutils iproute2 libnotify ];
    text = ''
      fail() {
        echo "qbittorrent: $1" >&2
        notify-send -a qbittorrent -i qbittorrent "qBittorrent" "$1" || true
        exit 1
      }

      [ -e /run/netns/qbit ] || fail "网络命名空间 qbit 不存在，见 systemctl status qbit-netns。"
      # 等 DHCP 拿到地址。
      for _ in $(seq 15); do
        [ -n "$(${netnsRun} ip -4 route show default)" ] && break
        sleep 1
      done
      [ -n "$(${netnsRun} ip -4 route show default)" ] || fail "qbit 空间没拿到 IP，见 journalctl -u qbit-netns-dhcp。"

      conf="''${XDG_CONFIG_HOME:-$HOME/.config}/qBittorrent/qBittorrent.conf"
      if [ ! -e "$conf" ]; then
        mkdir -p "$(dirname "$conf")"
        install -m 0644 ${initialConfig} "$conf"
      fi

      exec ${netnsRun} ${qbittorrent}/bin/qbittorrent-enhanced "$@"
    '';
  };
in
{
  environment.systemPackages = [
    launcher
    # 只要图标，不把没进命名空间的 qbittorrent-enhanced 放进 PATH。
    (pkgs.runCommand "qbittorrent-enhanced-icons" { } ''
      mkdir -p $out/share
      ln -s ${qbittorrent}/share/icons $out/share/icons
    '')
    (pkgs.makeDesktopItem {
      name = "qbittorrent-enhanced";
      desktopName = "qBittorrent Enhanced Edition";
      genericName = "BitTorrent 客户端";
      comment = "在独立网络命名空间里运行，不经过代理";
      exec = "qbittorrent %U";
      icon = "qbittorrent";
      categories = [ "Network" "FileTransfer" "P2P" "Qt" ];
      mimeTypes = [ "application/x-bittorrent" "x-scheme-handler/magnet" ];
      startupWMClass = "qbittorrent";
    })
  ];

  environment.etc."netns/qbit/resolv.conf".text = ''
    nameserver 223.5.5.5
    nameserver 119.29.29.29
  '';

  systemd.services.qbit-netns = {
    description = "Network namespace for qBittorrent (bypasses FlClash TUN)";
    bindsTo = [ "sys-subsystem-net-devices-${lan}.device" ];
    # 开机时等 NetworkManager 启用 ${lan}，再在它上面建 macvlan。
    wants = [ "network-online.target" ];
    after = [ "sys-subsystem-net-devices-${lan}.device" "network-online.target" ];
    path = with pkgs; [ iproute2 iptables procps ];
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = netnsUp;
      ExecStop = "${pkgs.iproute2}/bin/ip netns del qbit";
    };
  };

  systemd.services.qbit-netns-firewall = {
    description = "Open ports in the qBittorrent network namespace";
    bindsTo = [ "qbit-netns.service" ];
    partOf = [ "qbit-netns.service" ];
    after = [ "qbit-netns.service" ];
    wantedBy = [ "qbit-netns.service" "multi-user.target" ];
    path = with pkgs; [ iproute2 iptables ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = netnsFirewall;
    };
  };

  systemd.services.qbit-netns-dhcp = {
    description = "DHCP client of the qBittorrent network namespace";
    wantedBy = [ "multi-user.target" ];
    bindsTo = [ "qbit-netns.service" ];
    after = [ "qbit-netns.service" ];
    path = [ pkgs.iproute2 ];
    serviceConfig = {
      NetworkNamespacePath = "/run/netns/qbit";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      PrivateDevices = true;
      CapabilityBoundingSet = [ "CAP_NET_ADMIN" "CAP_NET_RAW" "CAP_NET_BIND_SERVICE" ];
      ExecStart = "${pkgs.busybox}/bin/udhcpc -f -i qbitwan0 -s ${dhcpScript}";
      Restart = "always";
      RestartSec = 5;
    };
  };

  security.wrappers.qbit-netns = {
    source = "${qbitNetns}/bin/qbit-netns";
    capabilities = "cap_sys_admin+ep";
    owner = "root";
    group = config.users.users.xkeyc.group;
    permissions = "u+rx,g+x";
  };

  boot.kernelModules = [ "macvlan" ];
}
