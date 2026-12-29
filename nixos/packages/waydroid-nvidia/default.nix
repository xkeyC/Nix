# waydroid-nvidia v0.4.0（https://github.com/Shiro836/waydroid-nvidia）完整 Nix 打包。
#
# 参考社区 flake yigexuanmu/waydroid-nvidia-nix 的打包层设计并升级到上游 v0.4.0（支持 NVIDIA
# 驱动 570–621 开源内核模块与 RTX 40 系列，核心驱动栈已全部用 Rust 重写），全部输入固定哈希、
# 纯 flake 可构建：
# - waydroid 主程序与 virglrenderer 从上游锁定提交源码构建并打补丁；
# - guest / native bundle / vendor 镜像直接取 v0.4.0 官方发布产物并在 postFixup 做完整 SHA256 校验；
# - 构建期把上游硬编码的 /usr、/etc/systemd/system/waydroid-container.service.d、systemctl enable
#   等 Arch 假设改写为适配 NixOS 的路径和行为。
{
  lib,
  stdenv,
  fetchFromGitHub,
  fetchurl,
  linkFarm,
  makeWrapper,
  meson,
  ninja,
  pkg-config,
  python3,
  python3Packages,
  libepoxy,
  libdrm,
  libgbm,
  libX11,
  expat,
  vulkan-headers,
  vulkan-loader,
  wayland,
  gtk3,
  dbus,
  lxc,
  kmod,
  iptables,
  nftables,
  iproute2,
  dnsmasq,
  getent,
  glibc,
  util-linux,
  binutils,
  e2fsprogs,
  zstd,
  coreutils,
  gnugrep,
  gnused,
  gawk,
  findutils,
  wl-clipboard,
  runtimeShell,
  withNftables ? false,
}:

let
  version = "0.4.0";
  tag = "v${version}";
  releaseBase = "https://github.com/Shiro836/waydroid-nvidia/releases/download/${tag}";

  wnv-src = fetchFromGitHub {
    owner = "Shiro836";
    repo = "waydroid-nvidia";
    rev = tag;
    hash = "sha256-l/EPBmGjZ5Vuaz88ZD5bwWiiso7/Gx5iEN7NF8YJXkI=";
  };

  # 上游 packaging/ci/pins.env 锁定的 waydroid 提交
  waydroid-src = fetchFromGitHub {
    owner = "waydroid";
    repo = "waydroid";
    rev = "a33a5c0b31d89d6ce687381104b30aff4dd2d330";
    hash = "sha256-V8TTnfnsujDnW9Q2SZN/+2jPxxtWLbiSTydK8Jv4QS0=";
  };

  # 上游 packaging/ci/pins.env 锁定的 virglrenderer 提交
  virgl-src = fetchurl {
    url = "https://gitlab.freedesktop.org/virgl/virglrenderer/-/archive/dc35e4db03144f81637c5ad061f61d3334b078fe/virglrenderer-dc35e4db03144f81637c5ad061f61d3334b078fe.tar.gz";
    hash = "sha256-zyxOv0v0FottVbTKxjs3QX2xFnVyxfVTxG0qfLqWGl4=";
  };

  waydroidPython = python3.withPackages (ps: with ps; [
    pygobject3
    dbus-python
    lxc
    gbinder-python
    pyclip
  ]);

  # 1. 带 NVIDIA 补丁的 Waydroid Python 工具
  waydroid-nvidia = stdenv.mkDerivation {
    pname = "waydroid-nvidia";
    inherit version;
    src = waydroid-src;

    patches = [
      "${wnv-src}/patches/waydroid/0001-nvidia-integration.patch"
      "${wnv-src}/waydroid/0001-lxc-nvidia-native-mounts.patch"
    ];

    postPatch = ''
      cmp ${wnv-src}/waydroid/nvidia_native.py tools/helpers/nvidia_native.py
      substituteInPlace tools/helpers/run.py tools/helpers/lxc.py \
        --replace-fail '"sh"' '"${runtimeShell}"'
      # NixOS 没有 /etc/ld.so.cache；glibc-shim 模式需要从 /run/opengl-driver{,-32}/lib 发现宿主 NVIDIA 库
      ${python3}/bin/python3 - <<'PY'
from pathlib import Path
p = Path("tools/helpers/nvidia_native.py")
src = p.read_text()
old = "    path = path or LD_SO_CACHE\n    try:\n"
new = (
    "    path = path or LD_SO_CACHE\n"
    "    if not os.path.exists(path):\n"
    "        out = []\n"
    "        for bits, dpath in ((64, '/run/opengl-driver/lib'), (32, '/run/opengl-driver-32/lib')):\n"
    "            if os.path.isdir(dpath):\n"
    "                for name in sorted(os.listdir(dpath)):\n"
    "                    if '.so' in name:\n"
    "                        full = os.path.realpath(os.path.join(dpath, name))\n"
    "                        if os.path.isfile(full):\n"
    "                            out.append((LD_CACHE_FLAGS[bits], name, full))\n"
    "        if out:\n"
    "            return out\n"
    "    try:\n"
)
assert old in src, "read_ld_cache pattern not found"
p.write_text(src.replace(old, new, 1))
PY
    '';

    nativeBuildInputs = [ waydroidPython makeWrapper ];
    buildInputs = [ nftables iptables dnsmasq gtk3 dbus lxc ];

    dontConfigure = true;
    buildPhase = "true";

    installPhase = ''
      patchShebangs tools/
      make install \
        DESTDIR=$out \
        PREFIX= \
        SYSCONFDIR=$out/etc \
        USE_NFTABLES=${if withNftables then "1" else "0"}
      patchShebangs $out/lib/waydroid
      wrapProgram $out/lib/waydroid/data/scripts/waydroid-net.sh \
        --prefix PATH : ${
          lib.makeBinPath [
            dnsmasq
            getent
            iproute2
            iptables
            nftables
          ]
        }
    '';
  };

  # 2. Host 端 Venus 渲染服务器（仅 venus 模式使用，按上游补丁从源码编译）
  virglrenderer-nvidia = stdenv.mkDerivation {
    pname = "virglrenderer-nvidia";
    inherit version;
    src = virgl-src;

    patches = [
      "${wnv-src}/patches/virglrenderer/0001-vtest-support-exporting-sync_file-fds-for-venus-sync.patch"
      "${wnv-src}/patches/virglrenderer/0002-vtest-support-importing-dmabufs-as-blob-resources-fo.patch"
      "${wnv-src}/patches/virglrenderer/0003-vtest-raise-listen-backlog-to-128.patch"
      "${wnv-src}/patches/virglrenderer/0004-wip-gpu-alloc-and-global-priority.patch"
    ];

    postPatch = ''
      cp ${wnv-src}/src/virglrenderer-vtest/vtest_gpu_alloc.c vtest/
      cp ${wnv-src}/src/virglrenderer-vtest/vtest_gpu_alloc.h vtest/
    '';

    nativeBuildInputs = [ meson ninja pkg-config python3 python3Packages.pyyaml ];
    buildInputs = [ libepoxy libdrm libgbm libX11 expat vulkan-headers vulkan-loader wayland ];

    mesonFlags = [
      "-Dvenus=true"
      "-Drender-server-worker=auto"
    ];

    postInstall = ''
      mkdir -p $out/lib/waydroid-nvidia
      mv $out/bin/virgl_test_server $out/lib/waydroid-nvidia/
      mv $out/libexec/virgl_render_server $out/lib/waydroid-nvidia/ 2>/dev/null || \
        mv $out/bin/virgl_render_server $out/lib/waydroid-nvidia/
      cp -L $out/lib/libvirglrenderer.so.1 $out/lib/waydroid-nvidia/
      rm -rf $out/bin $out/libexec
    '';
  };

  # 3. 官方 v0.4.0 发布产物（SHA256 与上游 SHA256SUMS 一致）
  guest-nvidia = stdenv.mkDerivation {
    pname = "guest-nvidia";
    inherit version;
    src = fetchurl {
      name = "waydroid-nvidia-guest-android-x86_64-${tag}.tar.zst";
      url = "${releaseBase}/waydroid-nvidia-guest-android-x86_64-${tag}.tar.zst";
      hash = "sha256-bCVG7xCwjd+yuX7hNKCLryDwYANVC3jnDW0haUxPuwM=";
    };
    dontUnpack = true;
    dontConfigure = true;
    dontBuild = true;
    nativeBuildInputs = [ zstd ];
    installPhase = ''
      mkdir -p $out/lib/waydroid-nvidia/guest
      tar --zstd -xf "$src" -C $out/lib/waydroid-nvidia/guest --strip-components=1
    '';
  };

  guest-prebuilts-nvidia = stdenv.mkDerivation {
    pname = "guest-prebuilts-nvidia";
    inherit version;
    src = fetchurl {
      name = "waydroid-nvidia-guest-prebuilts-${tag}.tar.zst";
      url = "${releaseBase}/waydroid-nvidia-guest-prebuilts-${tag}.tar.zst";
      hash = "sha256-r82Hjf4X+CIgWqGAOke3HhmCcfnb7Ep8fpF6xWt0YpA=";
    };
    dontUnpack = true;
    dontConfigure = true;
    dontBuild = true;
    nativeBuildInputs = [ zstd ];
    installPhase = ''
      mkdir -p $out/lib/waydroid-nvidia/guest
      tar --zstd -xf "$src" -C $out/lib/waydroid-nvidia/guest --strip-components=1
    '';
  };

  native-bundle-nvidia = fetchurl {
    name = "waydroid-nvidia-native-x86_64-${tag}.tar.zst";
    url = "${releaseBase}/waydroid-nvidia-native-x86_64-${tag}.tar.zst";
    hash = "sha256-tu5QPHdRjicjJY8MuchZooH3CCyuVZrcygHMYDl0xIo=";
  };

  vendor-image-nvidia =
    let
      imageName = "waydroid-nvidia-vendor-x86_64-${tag}.zip";
      channelName = "waydroid-nvidia-vendor-ota-${tag}.json";
    in
    linkFarm "waydroid-nvidia-vendor-x86_64-${tag}" [
      {
        name = imageName;
        path = fetchurl {
          name = imageName;
          url = "${releaseBase}/${imageName}";
          hash = "sha256-xImZXA8Hn0ICVxzMeROQlTYWG4DIB8GXI5QKCSCo5W0=";
        };
      }
      {
        name = channelName;
        path = fetchurl {
          name = channelName;
          url = "${releaseBase}/${channelName}";
          hash = "sha256-JMKh5swRmHoqmsxxb2psBp0DmbJMZPJapdKXzcBlXXk=";
        };
      }
    ];

  # 运行时和容器 ExecStartPre（driver-mode verify-active）所需的工具
  runtimePath = [
    binutils     # readelf: guest ABI/SONAME 门禁检查
    e2fsprogs    # debugfs: 读取 system.img / vendor.img
    util-linux   # unshare: 32 位门禁测试的独立 PID 命名空间
    glibc.bin    # getconf: glibc-shim 模式检查
    lxc
    kmod
    nftables
    dnsmasq
    iproute2
    iptables
    getent
    wl-clipboard
    coreutils
    gnugrep
    gnused
    gawk
    findutils
  ];

  # waydroid-nvidia-setup 使用带 dbus/gi/gbinder 的 waydroidPython
  setupPath = lib.makeBinPath ([ waydroidPython ] ++ runtimePath);
in
stdenv.mkDerivation {
  pname = "waydroid-nvidia-full";
  inherit version;

  nativeBuildInputs = [ zstd python3 makeWrapper ];

  # native/release/ 里的文件运行时会按 BUILD-RECORD.json 做 SHA256 校验，禁止 strip/patchELF
  dontStrip = true;
  dontPatchELF = true;

  buildInputs = [ lxc ];

  dontUnpack = true;
  dontConfigure = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall

    # 1. 打过补丁的 waydroid
    mkdir -p $out
    cp -r ${waydroid-nvidia}/* $out/
    chmod -R u+w $out

    # 2. host Venus 渲染器
    mkdir -p $out/lib/waydroid-nvidia
    cp -L ${virglrenderer-nvidia}/lib/waydroid-nvidia/* $out/lib/waydroid-nvidia/

    # 3. guest 组件（Venus HAL + gralloc + hwcomposer + ANGLE + SurfaceFlinger）
    mkdir -p $out/lib/waydroid-nvidia/guest
    for guest_dir in ${guest-nvidia}/lib/waydroid-nvidia/guest ${guest-prebuilts-nvidia}/lib/waydroid-nvidia/guest; do
      for f in $(find "$guest_dir" -type f); do
        rel="''${f#$guest_dir/}"
        install -Dm 644 "$f" "$out/lib/waydroid-nvidia/guest/$rel"
      done
    done
    chmod 755 $out/lib/waydroid-nvidia/guest/system/bin/surfaceflinger

    # 4. nvidia-prolapse（Rust 驱动栈 + vendor 镜像 + 门禁工具），用上游 install-native.sh 展开并校验
    native_root=$(mktemp -d)
    bash ${wnv-src}/packaging/native/install-native.sh \
      ${wnv-src} \
      ${native-bundle-nvidia} \
      ${vendor-image-nvidia}/waydroid-nvidia-vendor-x86_64-${tag}.zip \
      ${vendor-image-nvidia}/waydroid-nvidia-vendor-ota-${tag}.json \
      "$native_root" ${tag}
    cp -a "$native_root/usr/lib/waydroid-nvidia/." $out/lib/waydroid-nvidia/
    rm -rf "$native_root"

    # 上游运行时会比对两份 nvidia_native.py 的 sha256，保持内容完全一致
    cp $out/lib/waydroid/tools/helpers/nvidia_native.py \
      $out/lib/waydroid-nvidia/native/waydroid/nvidia_native.py

    # 5. systemd / tmpfiles / udev / setup 脚本
    mkdir -p $out/bin $out/lib/systemd/user $out/lib/tmpfiles.d $out/lib/udev/rules.d

    substituteInPlace $out/lib/systemd/system/waydroid-container.service \
      --replace-fail '/usr/bin/waydroid' "$out/bin/waydroid"

    cp ${wnv-src}/packaging/aur/waydroid-nvidia-bin/wd-venus.service \
      $out/lib/systemd/user/wd-venus.service
    substituteInPlace $out/lib/systemd/user/wd-venus.service \
      --replace-fail '/usr/lib/waydroid-nvidia' "$out/lib/waydroid-nvidia"

    cp ${wnv-src}/packaging/aur/waydroid-nvidia-bin/waydroid-venus.tmpfiles \
      $out/lib/tmpfiles.d/waydroid-venus.conf
    cp ${wnv-src}/packaging/aur/waydroid-nvidia-bin/waydroid-nvidia.rules \
      $out/lib/udev/rules.d/70-waydroid-nvidia.rules
    cp ${wnv-src}/packaging/aur/waydroid-nvidia-bin/waydroid-nvidia-gpu.rules \
      $out/lib/udev/rules.d/70-waydroid-nvidia-gpu.rules

    cp ${wnv-src}/packaging/aur/waydroid-nvidia-bin/waydroid-nvidia-setup \
      $out/bin/waydroid-nvidia-setup
    chmod +x $out/bin/waydroid-nvidia-setup

    # 6. 替换硬编码发行版路径（跳过哈希校验的 native/release/）
    mapfile -t to_patch < <(grep -rIl --exclude-dir=release \
      -e '/usr/lib/waydroid' -e '/usr/bin/python3' $out || true)
    subst() {
      local f
      for f in "''${to_patch[@]}"; do
        if grep -qF -- "$1" "$f"; then
          substituteInPlace "$f" --replace-fail "$1" "$2"
        fi
      done
    }

    wd_python=$(sed -n '1s/^#!//p' $out/lib/waydroid/waydroid.py)
    "$wd_python" -I -c 'import dbus.mainloop.glib, gi, gbinder, pyclip' \
      || { echo "waydroid.py interpreter ($wd_python) missing required modules" >&2; exit 1; }

    subst '/usr/lib/waydroid-nvidia' "$out/lib/waydroid-nvidia"
    subst '/usr/lib/udev/rules.d' "$out/lib/udev/rules.d"
    subst '/usr/lib/waydroid' "$out/lib/waydroid"
    subst '/usr/bin/python3' "$wd_python"

    # 7. NixOS 接管 /etc/systemd/system/waydroid-container.service.d，将脚本的写入重定向到 /var/lib，
    #    同时在构建期断言上游 render_override() 与 nixos/waydroid.nix 里的 unit 定义保持一致。
    subst '/etc/systemd/system/waydroid-container.service.d' \
      '/var/lib/waydroid-nvidia/systemd/waydroid-container.service.d'
    dropin=$out/share/waydroid-nvidia/systemd/waydroid-container.service.d/source-native.conf
    mkdir -p "$(dirname "$dropin")"
    "$wd_python" -B - "$out/lib/waydroid-nvidia/native/dev/source-native" > "$dropin" <<'PY'
import importlib.machinery, importlib.util, sys

loader = importlib.machinery.SourceFileLoader('source_native', sys.argv[1])
spec = importlib.util.spec_from_loader('source_native', loader)
module = importlib.util.module_from_spec(spec)
loader.exec_module(module)
assert module.PACKAGED, 'expected the packaged branch of dev/source-native'
sys.stdout.write(module.render_override(None))
PY

    expected=$(printf '%s\n' \
      '[Unit]' \
      'Wants=sys-subsystem-waydroid_nvidia-render.device' \
      'After=sys-subsystem-waydroid_nvidia-render.device' \
      "" \
      '[Service]' \
      "ExecStartPre=$wd_python $out/lib/waydroid-nvidia/native/dev/driver-mode verify-active")
    if [ "$(cat "$dropin")" != "$expected" ]; then
      echo "upstream render_override() changed: mirror it in nixos/waydroid.nix" >&2
      diff -u <(echo "$expected") "$dropin" >&2 || true
      exit 1
    fi

    for f in $out/lib/waydroid-nvidia/native/dev/source-native \
             $out/lib/waydroid-nvidia/native/dev/driver-mode; do
      if [ "$(head -1 "$f")" = '#!/usr/bin/env python3' ]; then
        sed -i "1s|.*|#!$wd_python|" "$f"
      fi
      [ "$(head -1 "$f")" = "#!$wd_python" ] || { echo "unpatched shebang: $f" >&2; exit 1; }
    done

    # 8. 修复 NixOS 下 setup 脚本的 PATH 和 systemctl enable（unit 由 NixOS 声明式启用），
    #    并给 $out/bin/waydroid 注入 runtimePath（避免 sudo waydroid upgrade -o 找不到 debugfs / lxc）
    rm -f $out/bin/waydroid
    makeWrapper $out/lib/waydroid/waydroid.py $out/bin/waydroid \
      --prefix PATH : "${lib.makeBinPath runtimePath}"

    path_line="export PATH=\"$out/bin:${setupPath}:\$PATH\""
    substituteInPlace $out/bin/waydroid-nvidia-setup \
      --replace-fail 'set -euo pipefail
# Tool output parsed here' "set -euo pipefail
$path_line
# Tool output parsed here" \
      --replace-fail 'systemctl enable --now waydroid-container.service' \
        'systemctl restart waydroid-container.service'

    # 9. 完整性检查
    for f in \
      $out/lib/waydroid-nvidia/virgl_test_server \
      $out/lib/waydroid-nvidia/virgl_render_server \
      $out/lib/waydroid-nvidia/libvirglrenderer.so.1 \
      $out/lib/waydroid-nvidia/guest/vendor/lib/hw/vulkan.virtio.so \
      $out/lib/waydroid-nvidia/guest/vendor/lib64/hw/vulkan.virtio.so \
      $out/lib/waydroid-nvidia/guest/vendor/lib64/libgbm_mesa_wrapper.so \
      $out/lib/waydroid-nvidia/guest/vendor/lib/egl/libEGL_angle.so \
      $out/lib/waydroid-nvidia/guest/vendor/lib64/egl/libEGL_angle.so \
      $out/lib/waydroid-nvidia/guest/vendor/lib64/egl/libGLESv2_angle.so \
      $out/lib/waydroid-nvidia/guest/vendor/lib64/hw/hwcomposer.waydroid.so \
      $out/lib/waydroid-nvidia/guest/system/bin/surfaceflinger \
      $out/lib/waydroid-nvidia/wd-native \
      $out/lib/waydroid-nvidia/native/PACKAGED \
      $out/lib/waydroid-nvidia/native/release/BUILD-RECORD.json \
      $out/lib/waydroid-nvidia/native/dev/driver-mode \
      $out/lib/waydroid-nvidia/native/packaging/native/vendor_image.py \
      $out/bin/waydroid-nvidia-setup \
      $out/bin/waydroid \
      $out/share/dbus-1/system.d/id.waydro.Container.conf \
      $out/lib/systemd/user/wd-venus.service \
      $out/lib/tmpfiles.d/waydroid-venus.conf \
      $out/lib/udev/rules.d/70-waydroid-nvidia.rules \
      $out/lib/udev/rules.d/70-waydroid-nvidia-gpu.rules
    do
      [ -f "$f" ] || { echo "missing: $f" >&2; exit 1; }
    done

    if grep -rIl --exclude-dir=release -e '/usr/lib/waydroid' -e '/usr/bin/python3' \
      -e '/etc/systemd/system/waydroid-container.service.d' $out; then
      echo "files above still hardcode /usr/lib/waydroid*, /usr/bin/python3 or the /etc drop-in" >&2
      exit 1
    fi

    cmp $out/lib/waydroid/tools/helpers/nvidia_native.py \
      $out/lib/waydroid-nvidia/native/waydroid/nvidia_native.py

    runHook postInstall
  '';

  postFixup = ''
    python3 -I ${./verify-bundle.py} $out/lib/waydroid-nvidia ${tag}
  '';

  passthru = { inherit runtimePath waydroidPython; };

  meta = {
    description = "GPU-accelerated Waydroid on NVIDIA (Shiro836/waydroid-nvidia v0.4.0)";
    homepage = "https://github.com/Shiro836/waydroid-nvidia";
    license = lib.licenses.mit;
    platforms = [ "x86_64-linux" ];
  };
}
