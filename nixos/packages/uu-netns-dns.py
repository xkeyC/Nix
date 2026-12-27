#!/usr/bin/env python3
"""uu 命名空间专属双端缓存 DNS 代理。

功能：
  1. 在 127.0.0.1:53 与 127.0.0.2:53 同时提供 UDP/TCP DNS 转发与缓存（最少缓存
     --min-cache-ttl 秒），上游直连公网 DNS，保持 uu.exe 路由与客户端解析一致。
  2. 127.0.0.1:53（给 Steam、RSI Launcher 及游戏使用）：始终返回上游真实 DNS
     响应，并被动记录命中规则后缀的域名解析出的 IPv4 地址（持久化到状态文件）。
  3. 127.0.0.2:53（仅通过 uu-netns-admin 挂载给 uu.exe）：共享同一份缓存，当
     uu.exe 在开启加速时预解析某游戏的锚点域名（如 Star Citizen 的
     prod.mcdn.robertsspaceindustries.com）时，将同组额外域名解析结果、预置 IP
     及从 127.0.0.1:53 实时学到的同后缀 IP 作为附加 A 记录一并返回给 uu.exe。
     这样在 Wine 缺少 Windows 内核驱动 uunetfilter.sys 的情况下，uu.exe 仍会把
     这些 IP 同时写入 Linux 路由表（dev UU）与 tun2proxy.dll 转发白名单，而客户端
     在 127.0.0.1:53 侧拿到的仍是完全纯净的真实解析。
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import signal
import socket
import struct
import sys
import threading
import time

MAX_CACHE_ENTRIES = 4096
MAX_LEARNED_PER_GROUP = 16
LEARNED_TTL_SECONDS = 7 * 86400
MAX_EXTRA_RECORDS = 16
NEGATIVE_CACHE_TTL = 60

# 规则组配置：
#   anchors: uu.exe 开启对应游戏加速时会预解析的锚点域名（小写）
#   companion_domains: 随锚点动态解析并注入给 uu.exe 的同游戏相关域名
#   seed_ips: 预置静态 IP（例如未在启动前命中的动态子域名 CDN VIP）
#   watch_suffixes: 在 127.0.0.1:53 被动学习 IPv4 A 记录的域名后缀
#   ignore_domains: uu.exe 本身就会预解析的域名，避免重复占用附加记录配额
INJECT_GROUPS: dict[str, dict] = {
    "star_citizen": {
        "anchors": {
            "prod.mcdn.robertsspaceindustries.com",
        },
        "companion_domains": [
            "robertsspaceindustries.com",
            "launcher2.robertsspaceindustries.com",
            "status.robertsspaceindustries.com",
            "media.robertsspaceindustries.com",
        ],
        "seed_ips": [
            # CIG *.mcdn.robertsspaceindustries.com 另一组 Google-Edge-Cache 下载 VIP
            "34.126.234.36",
        ],
        "watch_suffixes": (
            ".mcdn.robertsspaceindustries.com",
            ".robertsspaceindustries.com",
        ),
        "ignore_domains": {
            "prod.mcdn.robertsspaceindustries.com",
            "objects.robertsspaceindustries.com",
            "builds.robertsspaceindustries.com",
            "install.robertsspaceindustries.com",
            "cdn.robertsspaceindustries.com",
        },
    },
}


def decode_name(buf: bytes, offset: int) -> tuple[str, int]:
    labels: list[str] = []
    jumped = False
    end_offset = offset
    seen: set[int] = set()
    while offset < len(buf):
        length = buf[offset]
        if length == 0:
            offset += 1
            if not jumped:
                end_offset = offset
            break
        if (length & 0xC0) == 0xC0:
            if offset + 1 >= len(buf):
                raise ValueError("truncated pointer")
            ptr = ((length & 0x3F) << 8) | buf[offset + 1]
            if ptr in seen or ptr >= len(buf):
                raise ValueError("pointer loop")
            seen.add(ptr)
            if not jumped:
                end_offset = offset + 2
                jumped = True
            offset = ptr
        elif (length & 0xC0) == 0:
            offset += 1
            if offset + length > len(buf):
                raise ValueError("truncated label")
            labels.append(buf[offset : offset + length].decode("ascii", "replace"))
            offset += length
        else:
            raise ValueError("invalid label type")
    return ".".join(labels).lower(), end_offset


def parse_question(pkt: bytes) -> tuple[int, str, int, int, bytes]:
    if len(pkt) < 12:
        raise ValueError("packet too short")
    txid, _flags, qdcount = struct.unpack_from("!HHH", pkt, 0)
    if qdcount < 1:
        raise ValueError("no question")
    qname, qend = decode_name(pkt, 12)
    if qend + 4 > len(pkt):
        raise ValueError("truncated question")
    qtype, qclass = struct.unpack_from("!HH", pkt, qend)
    question_wire = pkt[12 : qend + 4]
    return txid, qname, qtype, qclass, question_wire


def extract_a_records(pkt: bytes) -> tuple[int, list[str], int]:
    """返回 (rcode, ipv4_list, min_ttl)。"""
    if len(pkt) < 12:
        return 2, [], 0
    _txid, flags, qdcount, ancount, _nscount, _arcount = struct.unpack_from("!HHHHHH", pkt, 0)
    rcode = flags & 0x0F
    off = 12
    for _ in range(qdcount):
        _, off = decode_name(pkt, off)
        off += 4
    ips: list[str] = []
    min_ttl = 3600
    for _ in range(ancount):
        if off >= len(pkt):
            break
        _, off = decode_name(pkt, off)
        if off + 10 > len(pkt):
            break
        rtype, rclass, ttl, rdlen = struct.unpack_from("!HHIH", pkt, off)
        off += 10
        if off + rdlen > len(pkt):
            break
        if rtype == 1 and rclass == 1 and rdlen == 4:
            ip = socket.inet_ntoa(pkt[off : off + 4])
            if ip not in ips:
                ips.append(ip)
            if ttl > 0:
                min_ttl = min(min_ttl, ttl)
        off += rdlen
    return rcode, ips, min_ttl


def build_a_response(txid: int, question_wire: bytes, ips: list[str], ttl: int) -> bytes:
    header = struct.pack("!HHHHHH", txid, 0x8180, 1, len(ips), 0, 0)
    parts = [header, question_wire]
    for ip in ips:
        parts.append(b"\xc0\x0c" + struct.pack("!HHIH", 1, 1, ttl, 4) + socket.inet_aton(ip))
    return b"".join(parts)


def build_servfail(txid: int, question_wire: bytes) -> bytes:
    return struct.pack("!HHHHHH", txid, 0x8182, 1, 0, 0, 0) + question_wire


def build_query(qname: str, qtype: int = 1, qclass: int = 1) -> bytes:
    txid = os.getpid() & 0xFFFF
    q = bytearray(struct.pack("!HHHHHH", txid, 0x0100, 1, 0, 0, 0))
    for label in qname.split("."):
        if not label:
            continue
        b = label.encode("ascii")
        q.append(len(b))
        q.extend(b)
    q.append(0)
    q.extend(struct.pack("!HH", qtype, qclass))
    return bytes(q)


class DualDnsProxy:
    def __init__(
        self,
        upstreams: list[str],
        min_cache_ttl: int,
        state_path: Path | None,
    ) -> None:
        self.upstreams = upstreams
        self.min_cache_ttl = min_cache_ttl
        self.state_path = state_path
        self._lock = threading.Lock()
        # (qname, qtype, qclass) -> (expire_monotonic, raw_response_bytes, a_records)
        self._cache: dict[tuple[str, int, int], tuple[float, bytes, list[str]]] = {}
        # group_name -> {ip: last_seen_unix_ts}
        self._learned: dict[str, dict[str, float]] = {g: {} for g in INJECT_GROUPS}
        self._load_state()

    def _load_state(self) -> None:
        if not self.state_path or not self.state_path.exists():
            return
        try:
            text = self.state_path.read_text(encoding="utf-8").strip()
            if not text:
                return
            data = json.loads(text)
            now = time.time()
            for group, entries in data.items():
                if group not in self._learned or not isinstance(entries, dict):
                    continue
                kept = {
                    ip: float(ts)
                    for ip, ts in entries.items()
                    if isinstance(ip, str) and now - float(ts) < LEARNED_TTL_SECONDS
                }
                self._learned[group] = kept
        except Exception as exc:
            print(f"uu-netns-dns: failed to load state {self.state_path}: {exc}", file=sys.stderr, flush=True)

    def _save_state_locked(self) -> None:
        if not self.state_path:
            return
        try:
            self.state_path.parent.mkdir(parents=True, exist_ok=True)
            tmp = self.state_path.with_suffix(".tmp")
            tmp.write_text(json.dumps(self._learned, indent=2, sort_keys=True), encoding="utf-8")
            os.replace(tmp, self.state_path)
        except Exception as exc:
            print(f"uu-netns-dns: failed to save state {self.state_path}: {exc}", file=sys.stderr, flush=True)

    def _learn_ips(self, qname: str, ips: list[str]) -> None:
        if not ips:
            return
        now = time.time()
        changed = False
        with self._lock:
            for group, cfg in INJECT_GROUPS.items():
                if qname in cfg.get("ignore_domains", ()):
                    continue
                if not any(qname == s.lstrip(".") or qname.endswith(s) for s in cfg["watch_suffixes"]):
                    continue
                bucket = self._learned[group]
                # 清理过期记录
                expired = [ip for ip, ts in bucket.items() if now - ts >= LEARNED_TTL_SECONDS]
                for ip in expired:
                    del bucket[ip]
                    changed = True
                for ip in ips:
                    if ip not in bucket:
                        print(f"uu-netns-dns: learned [{group}] {qname} -> {ip}", flush=True)
                        changed = True
                    bucket[ip] = now
                if len(bucket) > MAX_LEARNED_PER_GROUP:
                    newest = sorted(bucket.items(), key=lambda kv: kv[1], reverse=True)[:MAX_LEARNED_PER_GROUP]
                    self._learned[group] = dict(newest)
                    changed = True
            if changed:
                self._save_state_locked()

    def _query_upstream(self, req: bytes) -> bytes | None:
        for srv in self.upstreams:
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            sock.settimeout(2.0)
            try:
                sock.sendto(req, (srv, 53))
                resp, _ = sock.recvfrom(4096)
                if len(resp) >= 12:
                    return resp
            except OSError:
                continue
            finally:
                sock.close()
        return None

    def _resolve_cached(self, qname: str, qtype: int, qclass: int, raw_req: bytes) -> tuple[bytes | None, list[str]]:
        key = (qname, qtype, qclass)
        now = time.monotonic()
        with self._lock:
            hit = self._cache.get(key)
            if hit is not None and hit[0] > now:
                return hit[1], list(hit[2])

        resp = self._query_upstream(raw_req)
        if resp is None:
            return None, []

        rcode, ips, upstream_ttl = extract_a_records(resp)
        if rcode == 0 and ips:
            ttl = max(self.min_cache_ttl, upstream_ttl)
        elif rcode in (0, 3):
            ttl = min(NEGATIVE_CACHE_TTL, max(10, upstream_ttl))
        else:
            return resp, ips

        with self._lock:
            if len(self._cache) >= MAX_CACHE_ENTRIES:
                # 淘汰最早过期的四分之一
                oldest = sorted(self._cache.items(), key=lambda kv: kv[1][0])[: MAX_CACHE_ENTRIES // 4]
                for k, _ in oldest:
                    del self._cache[k]
            self._cache[key] = (now + ttl, resp, ips)
        return resp, ips

    def _collect_extra_ips(self, group: str, base_ips: list[str]) -> list[str]:
        cfg = INJECT_GROUPS[group]
        extras: list[str] = []
        seen = set(base_ips)

        def add_ip(ip: str) -> None:
            if ip not in seen and len(extras) < MAX_EXTRA_RECORDS:
                try:
                    socket.inet_aton(ip)
                except OSError:
                    return
                seen.add(ip)
                extras.append(ip)

        for ip in cfg.get("seed_ips", []):
            add_ip(ip)

        now = time.time()
        with self._lock:
            learned = sorted(
                ((ip, ts) for ip, ts in self._learned[group].items() if now - ts < LEARNED_TTL_SECONDS),
                key=lambda kv: kv[1],
                reverse=True,
            )
        for ip, _ in learned:
            add_ip(ip)

        for dom in cfg.get("companion_domains", []):
            _, ips = self._resolve_cached(dom, 1, 1, build_query(dom, 1, 1))
            for ip in ips:
                add_ip(ip)

        return extras

    def handle_packet(self, req: bytes, inject: bool) -> bytes:
        try:
            txid, qname, qtype, qclass, question_wire = parse_question(req)
        except ValueError:
            return req[:2] + b"\x81\x81" + req[4:12] if len(req) >= 12 else b""

        resp, ips = self._resolve_cached(qname, qtype, qclass, req)
        if resp is None:
            return build_servfail(txid, question_wire)

        if not inject and qtype == 1 and qclass == 1 and ips:
            self._learn_ips(qname, ips)

        if inject and qtype == 1 and qclass == 1 and ips:
            for group, cfg in INJECT_GROUPS.items():
                if qname in cfg["anchors"]:
                    extras = self._collect_extra_ips(group, ips)
                    if extras:
                        combined = ips + extras
                        print(
                            f"uu-netns-dns: inject [{group}] {qname} -> {ips} + {extras}",
                            flush=True,
                        )
                        return build_a_response(txid, question_wire, combined, self.min_cache_ttl)
                    break

        try:
            _, qend = decode_name(resp, 12)
            if qend + 4 == 12 + len(question_wire):
                return struct.pack("!H", txid) + resp[2:12] + question_wire + resp[qend + 4 :]
        except ValueError:
            pass
        return struct.pack("!H", txid) + resp[2:]


def serve_udp(proxy: DualDnsProxy, bind_ip: str, port: int, inject: bool, pool: ThreadPoolExecutor) -> socket.socket:
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((bind_ip, port))

    def worker(data: bytes, addr: tuple[str, int]) -> None:
        resp = proxy.handle_packet(data, inject=inject)
        if resp:
            try:
                sock.sendto(resp, addr)
            except OSError:
                pass

    def loop() -> None:
        while True:
            try:
                data, addr = sock.recvfrom(4096)
            except OSError:
                return
            pool.submit(worker, data, addr)

    threading.Thread(target=loop, daemon=True).start()
    return sock


def serve_tcp(proxy: DualDnsProxy, bind_ip: str, port: int, inject: bool, pool: ThreadPoolExecutor) -> socket.socket:
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((bind_ip, port))
    sock.listen(64)

    def handle_conn(conn: socket.socket) -> None:
        conn.settimeout(5.0)
        try:
            hdr = b""
            while len(hdr) < 2:
                chunk = conn.recv(2 - len(hdr))
                if not chunk:
                    return
                hdr += chunk
            msg_len = struct.unpack("!H", hdr)[0]
            body = b""
            while len(body) < msg_len:
                chunk = conn.recv(msg_len - len(body))
                if not chunk:
                    return
                body += chunk
            resp = proxy.handle_packet(body, inject=inject)
            if resp:
                conn.sendall(struct.pack("!H", len(resp)) + resp)
        except OSError:
            pass
        finally:
            conn.close()

    def loop() -> None:
        while True:
            try:
                conn, _ = sock.accept()
            except OSError:
                return
            pool.submit(handle_conn, conn)

    threading.Thread(target=loop, daemon=True).start()
    return sock


def main() -> int:
    ap = argparse.ArgumentParser(description="Dual-endpoint caching DNS proxy for uu netns")
    ap.add_argument("--client-ip", default="127.0.0.1")
    ap.add_argument("--inject-ip", default="127.0.0.2")
    ap.add_argument("--port", type=int, default=53)
    ap.add_argument("--min-cache-ttl", type=int, default=3600)
    ap.add_argument("--state-file", default="")
    ap.add_argument("--server", action="append", required=True)
    args = ap.parse_args()

    state_path = Path(args.state_file) if args.state_file else None
    proxy = DualDnsProxy(args.server, args.min_cache_ttl, state_path)
    pool = ThreadPoolExecutor(max_workers=32)

    sockets = [
        serve_udp(proxy, args.client_ip, args.port, inject=False, pool=pool),
        serve_tcp(proxy, args.client_ip, args.port, inject=False, pool=pool),
        serve_udp(proxy, args.inject_ip, args.port, inject=True, pool=pool),
        serve_tcp(proxy, args.inject_ip, args.port, inject=True, pool=pool),
    ]
    print(
        f"uu-netns-dns: listening on {args.client_ip}:{args.port} (clean) and "
        f"{args.inject_ip}:{args.port} (uu-inject), upstreams={args.server}, min_ttl={args.min_cache_ttl}s",
        flush=True,
    )

    stop = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stop.set())
    stop.wait()

    for s in sockets:
        s.close()
    pool.shutdown(wait=False)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
