# NInfer-all：支持 Ada Lovelace（RTX 4090 / sm_89）等架构的原生 C++/CUDA 推理引擎
# （https://github.com/iamwavecut/ninfer-all）。
#
# 上游 CI 直接发布包含 CUDA 13.4 运行时、cuBLAS、FFmpeg、dav1d 与 Mbed TLS 的 x64 预编译包
# （sm_75/80/86/89/120a），仅动态链接 glibc / libstdc++ / zlib 与宿主机驱动的 libcuda.so.1。
# 这里用 autoPatchelfHook 修补二进制与 backends/cuda13/libninfer-runtime.so，保留可执行文件与
# backends/、help/ 同目录（程序按 /proc/self/exe 定位后端），并在 $out/bin 放封装脚本补齐
# /run/opengl-driver/lib 与系统 CA 证书路径。
#
# 升级：更新 version、commit、hash（取自对应 Release 的 SHA256SUMS-*.txt）。
{ lib
, stdenv
, fetchurl
, autoPatchelfHook
, makeWrapper
, zstd
, zlib
}:

stdenv.mkDerivation (finalAttrs:
let
  commit = "6da936a12c67";
  archiveName = "ninfer-linux-x64-cuda13.4-sm75-80-86-89-120a-${commit}";
in
{
  pname = "ninfer-all";
  version = "2026-12-19.4";

  src = fetchurl {
    url = "https://github.com/iamwavecut/ninfer-all/releases/download/${finalAttrs.version}/${archiveName}.tar.zst.001";
    hash = "sha256-xkj9RmDOhG6depPbEUtM5u1dmrZTmixkWJoS9NeQs74=";
  };

  nativeBuildInputs = [
    autoPatchelfHook
    makeWrapper
    zstd
  ];

  buildInputs = [
    stdenv.cc.cc.lib
    zlib
  ];

  # libcuda.so.1 由宿主机 NVIDIA 驱动在 /run/opengl-driver/lib 提供。
  autoPatchelfIgnoreMissingDeps = [ "libcuda.so.1" ];

  unpackPhase = ''
    runHook preUnpack
    mkdir -p src
    tar --zstd -xf "$src" -C src --strip-components=1
    cd src
    runHook postUnpack
  '';

  dontConfigure = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall

    local appDir="$out/lib/ninfer-all"
    mkdir -p "$appDir" "$out/bin" "$out/share/ninfer-all"

    local bins=(
      ninfer
      ninfer-serve
      ninfer_bench
      ninfer-calibrate
      ninfer-perplexity
      ninfer-ngram-profile
    )

    for b in "''${bins[@]}"; do
      install -m755 "$b" "$appDir/$b"
    done

    cp -r backends help "$appDir/"
    install -m644 BUILD-INFO.json LICENSE "$out/share/ninfer-all/"
    install -m644 nvidia-application-profile.json "$out/share/ninfer-all/nvidia-application-profile.json"

    for b in "''${bins[@]}"; do
      makeWrapper "$appDir/$b" "$out/bin/$b" \
        --prefix LD_LIBRARY_PATH : "/run/opengl-driver/lib" \
        --set-default SSL_CERT_FILE "/etc/ssl/certs/ca-bundle.crt"
    done

    runHook postInstall
  '';

  meta = with lib; {
    description = "High-performance C++/CUDA LLM inference engine (NInfer-all, CUDA 13.4)";
    homepage = "https://github.com/iamwavecut/ninfer-all";
    license = licenses.asl20;
    platforms = [ "x86_64-linux" ];
    mainProgram = "ninfer-serve";
  };
})
