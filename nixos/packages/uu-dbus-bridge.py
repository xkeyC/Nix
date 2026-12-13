#!/usr/bin/env python3
"""D-Bus session bus 认证桥。

在 userns 内进程映射为 uid 0，libdbus 会发 AUTH EXTERNAL 30（uid 0），宿主 session bus
看到 socket 真实凭据是 uid 1000 后会拒绝连接，导致托盘图标（SNI）无法注册。
此桥在命名空间内代收客户端认证，向上游发送不带 uid 的 AUTH EXTERNAL，让宿主 bus 按
SO_PEERCRED 认证为真实用户，再双向转发字节流。
"""
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import urllib.parse


class BusAuthError(Exception):
    pass


def bus_address_path(address: str | None) -> str | None:
    for entry in (address or "").split(";"):
        kind, _, params = entry.partition(":")
        if kind != "unix":
            continue
        for param in params.split(","):
            key, _, value = param.partition("=")
            if key == "path":
                return urllib.parse.unquote(value)
    return None


def read_line(sock: socket.socket, buf: bytearray) -> str:
    while b"\r\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            raise BusAuthError("connection closed")
        buf += chunk
        if len(buf) > 16384:
            raise BusAuthError("auth line too long")
    line, _, rest = bytes(buf).partition(b"\r\n")
    buf[:] = rest
    return line.decode("ascii", "replace")


def connect_upstream(path: str) -> tuple[socket.socket, str]:
    upstream = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    upstream.connect(path)
    upstream.sendall(b"\0AUTH EXTERNAL\r\n")
    buf = bytearray()
    reply = read_line(upstream, buf)
    if reply.startswith("DATA"):
        upstream.sendall(b"DATA\r\n")
        reply = read_line(upstream, buf)
    if not reply.startswith("OK "):
        upstream.close()
        raise BusAuthError(f"upstream rejected auth: {reply}")
    return upstream, reply


def relay(src: socket.socket, dst: socket.socket) -> None:
    try:
        while data := src.recv(65536):
            dst.sendall(data)
    except OSError:
        pass
    for sock, how in ((dst, socket.SHUT_WR), (src, socket.SHUT_RD)):
        try:
            sock.shutdown(how)
        except OSError:
            pass


def serve_client(client: socket.socket, upstream_path: str) -> None:
    upstream: socket.socket | None = None
    try:
        buf = bytearray()
        while not buf:
            chunk = client.recv(4096)
            if not chunk:
                return
            buf += chunk
        if buf[0] != 0:
            return
        del buf[0]
        ok_line: str | None = None
        while True:
            line = read_line(client, buf)
            cmd, _, arg = line.partition(" ")
            if cmd == "AUTH" and arg.startswith("EXTERNAL"):
                if arg == "EXTERNAL":
                    client.sendall(b"DATA\r\n")
                    continue
            elif cmd == "DATA":
                pass
            elif cmd == "NEGOTIATE_UNIX_FD":
                client.sendall(b"ERROR\r\n")
                continue
            elif cmd == "BEGIN" and ok_line:
                assert upstream is not None
                upstream.sendall(b"BEGIN\r\n" + bytes(buf))
                break
            elif cmd in ("AUTH", "CANCEL"):
                client.sendall(b"REJECTED EXTERNAL\r\n")
                continue
            else:
                client.sendall(b"ERROR\r\n")
                continue
            if not ok_line:
                upstream, ok_line = connect_upstream(upstream_path)
            client.sendall(ok_line.encode() + b"\r\n")
        assert upstream is not None
        threading.Thread(target=relay, args=(upstream, client), daemon=True).start()
        relay(client, upstream)
    except (OSError, BusAuthError):
        pass
    finally:
        client.close()
        if upstream is not None:
            upstream.close()


def main() -> int:
    if len(sys.argv) < 2:
        print(f"usage: {sys.argv[0]} <command> [args...]", file=sys.stderr)
        return 2

    env = dict(os.environ)
    upstream_path = bus_address_path(env.get("DBUS_SESSION_BUS_ADDRESS"))
    server: socket.socket | None = None
    bridge_path: Path | None = None

    if upstream_path and os.path.exists(upstream_path):
        runtime_dir = Path(env.get("XDG_RUNTIME_DIR") or tempfile.gettempdir()) / "uu-accel"
        runtime_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        bridge_path = runtime_dir / f"bus-{os.getpid()}"
        bridge_path.unlink(missing_ok=True)
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(str(bridge_path))
        server.listen(64)
        env["DBUS_SESSION_BUS_ADDRESS"] = f"unix:path={bridge_path}"

        def accept_loop() -> None:
            assert server is not None
            while True:
                try:
                    client, _ = server.accept()
                except OSError:
                    return
                threading.Thread(
                    target=serve_client,
                    args=(client, upstream_path),
                    daemon=True,
                ).start()

        threading.Thread(target=accept_loop, daemon=True).start()

    child = subprocess.Popen(sys.argv[1:], env=env)
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, lambda signum, _: child.send_signal(signum))
    try:
        return child.wait()
    finally:
        if server is not None:
            server.close()
        if bridge_path is not None:
            bridge_path.unlink(missing_ok=True)


if __name__ == "__main__":
    raise SystemExit(main())
