# Waydroid + NVIDIA GPU 硬件加速（Shiro836/waydroid-nvidia v0.4.0）与 ARM 转译（libndk / libhoudini）。
#
# 初次部署步骤（nixos-rebuild switch 之后）：
#   1. 初始化 Waydroid 与 NVIDIA 加速镜像（默认 nvidia-prolapse 模式，VANILLA；需要谷歌服务加 -s GAPPS）：
#        sudo waydroid-nvidia-setup
#      （注意：每次升级 NVIDIA 驱动或本包后都需重新执行一次 sudo waydroid-nvidia-setup）
#   2. 安装 ARM 转译层（本机为 AMD Ryzen 7 7800X3D，默认推荐 libndk；如需切换 Intel 的 libhoudini 可指定 libhoudini）：
#        sudo waydroid-arm-setup install libndk
#   3. 启动 Waydroid 会话并安装 APK：
#        waydroid session start
#        waydroid show-full-ui
#        waydroid app install /path/to/game.apk
#
# 常用排障：
#   - 检查 GPU 是否已启用 NVIDIA 加速：sudo waydroid shell dumpsys SurfaceFlinger | grep GLES
#   - 检查 ARM ABI 与原生桥接：sudo waydroid shell getprop ro.product.cpu.abilist
#   - 刷新率超过 333 Hz 可能卡顿，可用 sudo waydroid-nvidia-setup --refresh 144 限速
#   - 如某个手游在 libndk 下异常，可切换 libhoudini：sudo waydroid-arm-setup install libhoudini
{ config, lib, pkgs, ... }:

let
  wnv = pkgs.callPackage ./packages/waydroid-nvidia {
    # 内核 7.3.9 没有 legacy ip_tables 模块，waydroid-net.sh 需要走 nftables（与上游 PKGBUILD 的 USE_NFTABLES=1 一致）
    withNftables = true;
  };

  # Android 13（LineageOS 20）ARM 转译预编译库，源码与 casualsnek/waydroid_script 对齐并固定哈希。
  libndkSrc = pkgs.fetchFromGitHub {
    owner = "supremegamers";
    repo = "vendor_google_proprietary_ndk_translation-prebuilt";
    rev = "68734c52556d3d7a6db34c603dd9276915c29f2f";
    hash = "sha256-hYpCOuyL/XkjONU7KfE6CU+14jbSzp9JBc8NmET6jXw=";
  };

  libhoudiniSrc = pkgs.fetchFromGitHub {
    owner = "supremegamers";
    repo = "vendor_intel_proprietary_houdini";
    rev = "2f8f088671182e17e67321e098e8411a3972a628";
    hash = "sha256-eXkgwP3n5y2XDRB4yDEivpWvhZuPlvUy5/hjALt6cFs=";
  };

  waydroidGbinderConf = pkgs.writeText "waydroid.conf" ''
    [Protocol]
    /dev/binder = aidl2
    /dev/vndbinder = aidl2
    /dev/hwbinder = hidl

    [ServiceManager]
    /dev/binder = aidl2
    /dev/vndbinder = aidl2
    /dev/hwbinder = hidl
  '';

  # 离线/声明式 ARM 转译安装与切换工具（直接操作 Waydroid overlay/system 与 waydroid.cfg [properties]，
  # 不触碰 vendor.img，与 waydroid-nvidia 完全兼容）。
  waydroidArmSetup = pkgs.writeScriptBin "waydroid-arm-setup" ''
    #!${pkgs.python3}/bin/python3
    import configparser
    import glob
    import os
    import pathlib
    import shutil
    import subprocess
    import sys

    CFG_PATH = pathlib.Path("/var/lib/waydroid/waydroid.cfg")
    OVERLAY_SYS = pathlib.Path("/var/lib/waydroid/overlay/system")
    WAYDROID_BIN = "${wnv}/bin/waydroid"
    LIBNDK_PREBUILTS = pathlib.Path("${libndkSrc}/prebuilts")
    LIBHOUDINI_PREBUILTS = pathlib.Path("${libhoudiniSrc}/prebuilts")

    NDK_PROPS = {
        "ro.product.cpu.abilist": "x86_64,x86,arm64-v8a,armeabi-v7a,armeabi",
        "ro.product.cpu.abilist32": "x86,armeabi-v7a,armeabi",
        "ro.product.cpu.abilist64": "x86_64,arm64-v8a",
        "ro.dalvik.vm.native.bridge": "libndk_translation.so",
        "ro.enable.native.bridge.exec": "1",
        "ro.vendor.enable.native.bridge.exec": "1",
        "ro.vendor.enable.native.bridge.exec64": "1",
        "ro.ndk_translation.version": "0.2.3",
        "ro.dalvik.vm.isa.arm": "x86",
        "ro.dalvik.vm.isa.arm64": "x86_64",
    }

    HOUDINI_PROPS = {
        "ro.product.cpu.abilist": "x86_64,x86,arm64-v8a,armeabi-v7a,armeabi",
        "ro.product.cpu.abilist32": "x86,armeabi-v7a,armeabi",
        "ro.product.cpu.abilist64": "x86_64,arm64-v8a",
        "ro.dalvik.vm.native.bridge": "libhoudini.so",
        "ro.enable.native.bridge.exec": "1",
        "ro.dalvik.vm.isa.arm": "x86",
        "ro.dalvik.vm.isa.arm64": "x86_64",
    }

    ALL_PROP_KEYS = set(NDK_PROPS) | set(HOUDINI_PROPS)

    NDK_FILES = [
        "bin/arm",
        "bin/arm64",
        "bin/ndk_translation_program_runner_binfmt_misc",
        "bin/ndk_translation_program_runner_binfmt_misc_arm64",
        "etc/binfmt_misc",
        "etc/cpuinfo.arm.txt",
        "etc/cpuinfo.arm64.txt",
        "etc/ld.config.arm.txt",
        "etc/ld.config.arm64.txt",
        "etc/init/ndk_translation.rc",
        "lib/arm",
        "lib64/arm64",
        "lib/libndk*",
        "lib64/libndk*",
    ]

    HOUDINI_FILES = [
        "bin/arm",
        "bin/arm64",
        "bin/houdini",
        "bin/houdini64",
        "etc/binfmt_misc",
        "etc/init/houdini.rc",
        "lib/arm",
        "lib/libhoudini.so",
        "lib64/arm64",
        "lib64/libhoudini.so",
    ]

    HOUDINI_RC = """\
    # Enable native bridge for target executables
    on early-init
        mount binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc

    on property:ro.enable.native.bridge.exec=1
        exec -- /system/bin/sh -c "echo ':arm_exe:M::\\\\x7f\\\\x45\\\\x4c\\\\x46\\\\x01\\\\x01\\\\x01\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x02\\\\x00\\\\x28::/system/bin/houdini:P' > /proc/sys/fs/binfmt_misc/register"
        exec -- /system/bin/sh -c "echo ':arm_dyn:M::\\\\x7f\\\\x45\\\\x4c\\\\x46\\\\x01\\\\x01\\\\x01\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x03\\\\x00\\\\x28::/system/bin/houdini:P' >> /proc/sys/fs/binfmt_misc/register"
        exec -- /system/bin/sh -c "echo ':arm64_exe:M::\\\\x7f\\\\x45\\\\x4c\\\\x46\\\\x02\\\\x01\\\\x01\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x02\\\\x00\\\\xb7::/system/bin/houdini64:P' >> /proc/sys/fs/binfmt_misc/register"
        exec -- /system/bin/sh -c "echo ':arm64_dyn:M::\\\\x7f\\\\x45\\\\x4c\\\\x46\\\\x02\\\\x01\\\\x01\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x00\\\\x03\\\\x00\\\\xb7::/system/bin/houdini64:P' >> /proc/sys/fs/binfmt_misc/register"
    """


    def usage():
        print(
            "用法:\n"
            "  sudo waydroid-arm-setup install [libndk|libhoudini]   # 默认 libndk（推荐 AMD CPU）\n"
            "  sudo waydroid-arm-setup uninstall                     # 移除 ARM 转译层\n"
            "  waydroid-arm-setup status                             # 查看当前配置"
        )


    def read_cfg():
        if not CFG_PATH.is_file():
            sys.exit(f"未找到 {CFG_PATH}，请先运行: sudo waydroid-nvidia-setup")
        cp = configparser.ConfigParser()
        cp.optionxform = str
        cp.read(CFG_PATH)
        if "waydroid" not in cp:
            sys.exit(f"{CFG_PATH} 缺少 [waydroid] 段，请先运行: sudo waydroid-nvidia-setup")
        if "properties" not in cp:
            cp["properties"] = {}
        return cp


    def clean_overlay_files():
        for pattern in NDK_FILES + HOUDINI_FILES:
            for match in glob.glob(str(OVERLAY_SYS / pattern)):
                p = pathlib.Path(match)
                if p.is_symlink() or p.is_file():
                    p.unlink()
                elif p.is_dir():
                    shutil.rmtree(p)


    def fix_perms(root_dir: pathlib.Path):
        for current_root, dirs, files in os.walk(root_dir):
            cur = pathlib.Path(current_root)
            rel_parts = cur.relative_to(OVERLAY_SYS).parts
            in_bin = "bin" in rel_parts
            os.chown(cur, 0, 2000 if in_bin else 0)
            os.chmod(cur, 0o755)
            for name in files:
                fp = cur / name
                if fp.is_symlink():
                    continue
                is_exec = in_bin or (fp.stat().st_mode & 0o111) != 0
                os.chown(fp, 0, 2000 if in_bin else 0)
                os.chmod(fp, 0o755 if is_exec else 0o644)


    def copy_tree_writable(src: pathlib.Path, dst: pathlib.Path):
        for current_root, dirs, files in os.walk(src):
            rel = pathlib.Path(current_root).relative_to(src)
            target_dir = dst / rel
            target_dir.mkdir(parents=True, exist_ok=True)
            for name in files:
                s = pathlib.Path(current_root) / name
                d = target_dir / name
                if d.exists() or d.is_symlink():
                    d.unlink()
                if s.is_symlink():
                    os.symlink(os.readlink(s), d)
                else:
                    shutil.copy2(s, d)


    def stop_container():
        subprocess.run(["systemctl", "stop", "waydroid-container.service"], check=False)


    def apply_upgrade_and_start():
        env = os.environ.copy()
        env["PATH"] = "${lib.makeBinPath wnv.runtimePath}:" + env.get("PATH", "")
        subprocess.run([WAYDROID_BIN, "upgrade", "-o"], check=True, env=env)
        subprocess.run(["systemctl", "restart", "waydroid-container.service"], check=True)


    def cmd_status():
        if not CFG_PATH.is_file():
            print("Waydroid 尚未初始化（缺少 /var/lib/waydroid/waydroid.cfg）")
            return
        cp = read_cfg()
        bridge = cp["properties"].get("ro.dalvik.vm.native.bridge", "(未启用)")
        abilist = cp["properties"].get("ro.product.cpu.abilist", "(默认 x86)")
        overlays = cp["waydroid"].get("mount_overlays", "(未设置)")
        print(f"native.bridge : {bridge}")
        print(f"cpu.abilist   : {abilist}")
        print(f"mount_overlays: {overlays}")
        print(f"libndk  files : {'已安装' if (OVERLAY_SYS / 'lib64/libndk_translation.so').exists() else '未安装'}")
        print(f"houdini files : {'已安装' if (OVERLAY_SYS / 'lib64/libhoudini.so').exists() else '未安装'}")


    def cmd_install(kind: str):
        if os.geteuid() != 0:
            sys.exit("需要 root 权限，请使用 sudo waydroid-arm-setup ...")
        if kind not in ("libndk", "libhoudini"):
            sys.exit(f"不支持的转译层: {kind}（可选 libndk 或 libhoudini）")

        cp = read_cfg()
        print("==> 停止 waydroid-container.service")
        stop_container()

        print("==> 清理旧的 ARM 转译 overlay 文件")
        OVERLAY_SYS.mkdir(parents=True, exist_ok=True)
        clean_overlay_files()

        if kind == "libndk":
            print(f"==> 安装 Android 13 libndk 到 {OVERLAY_SYS}")
            copy_tree_writable(LIBNDK_PREBUILTS, OVERLAY_SYS)
            props = NDK_PROPS
        else:
            print(f"==> 安装 Android 13 libhoudini 到 {OVERLAY_SYS}")
            copy_tree_writable(LIBHOUDINI_PREBUILTS, OVERLAY_SYS)
            rc = OVERLAY_SYS / "etc/init/houdini.rc"
            rc.parent.mkdir(parents=True, exist_ok=True)
            rc.write_text(HOUDINI_RC)
            props = HOUDINI_PROPS

        fix_perms(OVERLAY_SYS)

        cp["waydroid"]["mount_overlays"] = "True"
        for k in ALL_PROP_KEYS:
            cp["properties"].pop(k, None)
        for k, v in props.items():
            cp["properties"][k] = v

        with open(CFG_PATH, "w") as f:
            cp.write(f)

        print("==> 刷新 waydroid_base.prop 并重启 waydroid-container.service")
        apply_upgrade_and_start()
        print(f"完成：已启用 {kind}（ARM64 / ARM32 转译）。运行 `waydroid session start` 启动 Android。")


    def cmd_uninstall():
        if os.geteuid() != 0:
            sys.exit("需要 root 权限，请使用 sudo waydroid-arm-setup uninstall")
        cp = read_cfg()
        stop_container()
        clean_overlay_files()
        for k in ALL_PROP_KEYS:
            cp["properties"].pop(k, None)
        with open(CFG_PATH, "w") as f:
            cp.write(f)
        apply_upgrade_and_start()
        print("已移除 ARM 转译层并恢复默认属性。")


    def main():
        args = sys.argv[1:]
        if not args or args[0] in ("-h", "--help"):
            usage()
            return
        if args[0] == "status":
            cmd_status()
        elif args[0] == "install":
            cmd_install(args[1] if len(args) > 1 else "libndk")
        elif args[0] == "uninstall":
            cmd_uninstall()
        else:
            usage()
            sys.exit(1)


    if __name__ == "__main__":
        main()
  '';
in
{
  environment.systemPackages = [
    wnv
    waydroidArmSetup
  ];

  # 本机内核 7.3.9 已将 ANDROID_BINDER_IPC / ANDROID_BINDERFS / PSI / UDMABUF 编译进内核（=y），
  # 不再往 boot.kernelModules 写 binder_linux，避免 systemd-modules-load 报找不到 .ko。
  environment.etc."gbinder.d/waydroid.conf".source = waydroidGbinderConf;

  # LXC（waydroid shell / lxc-info / 容器启动均依赖）
  virtualisation.lxc.enable = true;

  # 放行 waydroid0 网桥，让 Android 容器通过宿主访问网络
  networking.firewall.trustedInterfaces = [ "waydroid0" ];

  # 注册 id.waydro.Container D-Bus 策略（缺少它容器服务会报 Request to own name refused by policy）
  services.dbus.packages = [ wnv ];

  # udev 规则：为 NVIDIA render 节点创建 systemd device unit，以及 /dev/udmabuf 权限
  services.udev.packages = [ wnv ];

  # tmpfiles：/run/waydroid-venus 目录与 dnsmasq 租约目录 /var/lib/misc
  systemd.tmpfiles.packages = [ wnv ];
  systemd.tmpfiles.rules = [ "d /var/lib/misc 0755 root root -" ];

  # 容器服务：等待 NVIDIA render 节点就绪，启动前由 driver-mode verify-active 校验驱动与镜像一致性
  systemd.services.waydroid-container = {
    description = "Waydroid Container (NVIDIA)";
    wantedBy = [ "multi-user.target" ];
    wants = [ "sys-subsystem-waydroid_nvidia-render.device" ];
    after = [ "sys-subsystem-waydroid_nvidia-render.device" ];
    path = wnv.runtimePath ++ [ config.system.path ];
    preStart = "${wnv.waydroidPython}/bin/python3 ${wnv}/lib/waydroid-nvidia/native/dev/driver-mode verify-active";
    serviceConfig = {
      UMask = "0022";
      BusName = "id.waydro.Container";
      ExecStart = "${wnv}/bin/waydroid container start";
      Type = "dbus";
    };
  };

  # Venus 渲染服务（默认 nvidia-prolapse 模式不使用，不自启；如需切到 --mode venus 再手动启动即可）
  systemd.user.services.wd-venus = {
    description = "Venus vtest render server for waydroid-nvidia";
    serviceConfig = {
      Type = "simple";
      ExecStart = "${wnv}/lib/waydroid-nvidia/virgl_test_server --venus --multi-clients --socket-path /run/waydroid-venus/venus.sock";
      Environment = [
        "RENDER_SERVER_EXEC_PATH=${wnv}/lib/waydroid-nvidia/virgl_render_server"
        "LD_LIBRARY_PATH=${wnv}/lib/waydroid-nvidia:/run/opengl-driver/lib:${pkgs.vulkan-loader}/lib"
        "VK_DRIVER_FILES=/run/opengl-driver/share/vulkan/icd.d/nvidia_icd.json"
      ];
      Restart = "on-failure";
      RestartSec = 1;
    };
  };
}
