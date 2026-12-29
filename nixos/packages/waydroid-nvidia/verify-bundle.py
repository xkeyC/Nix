import hashlib
import json
import pathlib
import sys

lib, tag = pathlib.Path(sys.argv[1]), sys.argv[2]
bundle = lib / "native" / "release"
record = json.loads((bundle / "BUILD-RECORD.json").read_text())
if record.get("format") != 2:
    sys.exit(f'BUILD-RECORD.json is format {record.get("format")}, expected 2')
if record.get("release") != tag:
    sys.exit(f'BUILD-RECORD.json is release {record.get("release")!r}, expected {tag!r}')

# 校验 payload/gate、glibc-shim、driver 三组文件，与上游 install-native.sh 一致
for tops, key in (
    (("payload", "gate"), "files"),
    (("glibc-shim",), "glibc_shim_files"),
    (("driver",), "driver_files"),
):
    want = record.get(key) or {}
    have = {
        str(p.relative_to(bundle))
        for top in tops
        for p in (bundle / top).rglob("*")
        if p.is_file()
    }
    if have != set(want):
        sys.exit(f"{key}: bundle differs from BUILD-RECORD.json: {sorted(have ^ set(want))[:5]}")
    bad = [
        r
        for r, d in want.items()
        if hashlib.sha256((bundle / r).read_bytes()).hexdigest() != d
    ]
    if bad:
        sys.exit(f"{key}: {len(bad)} files fail their sha256 (first {bad[0]})")

# 校验 vendor 镜像与其 OTA channel 元数据匹配（sha256 == id）
(channel,) = json.loads(
    (lib / "vendor" / f"waydroid-nvidia-vendor-ota-{tag}.json").read_text()
)["response"]
image = lib / "vendor" / channel["filename"]
if not image.is_file():
    sys.exit(f"vendor image {image} is missing")
digest = hashlib.sha256()
with open(image, "rb") as f:
    for block in iter(lambda: f.read(1 << 20), b""):
        digest.update(block)
if digest.hexdigest() != channel["id"]:
    sys.exit(f"vendor image {image} does not match its channel id")

print(
    f'verified: {len(record["files"])} bundle files + '
    f'{len(record.get("glibc_shim_files") or {})} glibc-shim files + '
    f'{len(record.get("driver_files") or {})} driver files, '
    f'vendor image {channel["filename"]}'
)
