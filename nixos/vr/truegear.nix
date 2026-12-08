# TrueGear Player：触介（TrueGear）体感服的 Linux 控制面板、后台守护进程与效果编辑器
# （打包见 packages/truegear-player.nix）。
#   * 后台守护进程通过 BlueZ（D-Bus）连接 BLE 背心，并监听 ws://127.0.0.1:18233/v1/tact/ 供游戏 SDK/Mod 调用。
#   * 遵循上游设计，truegear-daemon 用户服务不开机自启：打开「TrueGear Player」时自动通过
#     systemctl --user start truegear-daemon 拉起，退出面板时停止。
#   * 查看状态或日志：
#       systemctl --user status truegear-daemon
#       journalctl --user -u truegear-daemon -f
{ pkgs, ... }:

let
  truegear-player = pkgs.callPackage ./packages/truegear-player.nix { };
in
{
  environment.systemPackages = [ truegear-player ];

  systemd.user.services.truegear-daemon = {
    description = "TrueGear haptic vest daemon";
    after = [ "bluetooth.target" ];
    serviceConfig = {
      ExecStart = "${truegear-player}/bin/truegear-daemon";
      Restart = "on-failure";
      RestartSec = 5;
    };
  };
}
