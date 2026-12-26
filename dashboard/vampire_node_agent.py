#!/usr/bin/env python3
"""
Vampire Node Sync Agent
=======================
Synchronizes a Vampire Node with the Gateway Vampire Dashboard (:7500):
- Reports active local TCP & UDP listening sockets (excluding reserved 2244, 7500 & 20000).
- Pulls assigned ports & Dashboard port forwarding rules (single, range, 0-Max 0-65535).
- Hosts temporary HTTP Port Verification Pages + UDP Echo Responders requested via Dashboard (:7500).
- Hot-reloads `frpc` via local admin API (127.0.0.1:17400) with zero tunnel drops.
"""

import hashlib
import json
import os
import re
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

VAMPIRE_DIR = os.environ.get("VAMPIRE_DIR", "/etc/vampire")
NODE_ENV_FILE = os.path.join(VAMPIRE_DIR, "node.env")
FRPC_TOML = os.path.join(VAMPIRE_DIR, "frpc.toml")
FRPC_BIN = os.environ.get("FRPC_BIN", "/usr/local/bin/frpc")
SKIP_PORTS = {2244, 7500, 20000, 17400, 17500}

# port -> {"stop": threading.Event, "tcp": socket, "udp": socket}
ACTIVE_TEST_PAGES = {}
TEST_LOCK = threading.Lock()


def render_test_page_html(port, gateway_ip, node_name):
    ts = time.strftime("%Y-%m-%d %H:%M:%S UTC", time.gmtime())
    host = socket.gethostname()
    return f"""<!DOCTYPE html><html lang="en"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1.0">
<title>Port {port} Verified — Vampire IP Routing</title>
<style>body{{background:#07070c;color:#f1f5f9;font-family:system-ui,-apple-system,sans-serif;display:flex;align-items:center;justify-content:center;min-height:100vh;margin:0;padding:16px}}
.c{{background:rgba(15,15,26,.95);border:1px solid rgba(56,189,248,.45);border-radius:24px;padding:38px;text-align:center;max-width:560px;box-shadow:0 24px 60px rgba(0,0,0,.85)}}
h1{{background:linear-gradient(135deg,#fff 20%,#38bdf8 65%,#c084fc 100%);-webkit-background-clip:text;-webkit-text-fill-color:transparent;font-size:2.1rem;margin:12px 0}}
.b{{display:inline-flex;align-items:center;gap:8px;background:rgba(34,197,94,.16);border:1px solid rgba(34,197,94,.45);color:#4ade80;padding:6px 16px;border-radius:999px;font-size:.82rem;font-weight:700}}
.d{{width:8px;height:8px;background:#22c55e;border-radius:50%;box-shadow:0 0 10px #22c55e}}
.box{{background:#040409;border:1px solid rgba(168,85,247,.25);border-radius:12px;padding:14px;margin-top:18px;text-align:left;font-family:monospace;font-size:.84rem;color:#cbd5e1;line-height:1.85}}
.btn{{display:inline-block;margin-top:18px;background:#7e22ce;color:#fff;text-decoration:none;padding:10px 22px;border-radius:10px;font-weight:700;font-size:.88rem}}
</style></head><body><div class="c">
<div class="b"><div class="d"></div>Forwarding Verified &mdash; Port {port} Live</div>
<h1>🦇 Port {port} Works!</h1>
<p style="color:#94a3b8;font-size:.94rem;">Traffic to <strong>{gateway_ip}:{port}</strong> successfully routed through the Vampire Tunnel directly into your Node server.</p>
<div class="box">
&bull; Verified Public Port: <strong style="color:#4ade80;">{port} (TCP HTTP + UDP Echo)</strong><br>
&bull; Gateway Endpoint: <code>{gateway_ip}:{port}</code><br>
&bull; Node Name / Host: <code>{node_name} ({host})</code><br>
&bull; Verified At: <code>{ts}</code>
</div>
<a class="btn" href="http://{gateway_ip}:7500" target="_blank">Manage or Stop Test Page in Dashboard (:7500)</a>
</div></body></html>"""


def _tcp_test_loop(sock, stop_evt, port, gateway_ip, node_name):
    while not stop_evt.is_set():
        try:
            conn, _ = sock.accept()
        except Exception:
            if stop_evt.is_set():
                break
            continue
        try:
            conn.settimeout(0.8)
            try:
                conn.recv(1024)
            except Exception:
                pass
            body = render_test_page_html(port, gateway_ip, node_name).encode("utf-8")
            hdr = (
                "HTTP/1.1 200 OK\r\n"
                "Content-Type: text/html; charset=utf-8\r\n"
                f"Content-Length: {len(body)}\r\n"
                "Connection: close\r\n\r\n"
            ).encode("ascii")
            conn.sendall(hdr + body)
        except Exception:
            pass
        finally:
            try:
                conn.close()
            except Exception:
                pass


def _udp_test_loop(usock, stop_evt, port):
    while not stop_evt.is_set():
        try:
            data, addr = usock.recvfrom(512)
            if data:
                usock.sendto(f"VAMPIRE_PONG:{port}".encode("ascii"), addr)
        except socket.timeout:
            continue
        except Exception:
            if stop_evt.is_set():
                break


def sync_test_pages(desired_ports, gateway_ip, node_name):
    want = {int(p) for p in (desired_ports or []) if str(p).isdigit() and int(p) not in SKIP_PORTS and 1 <= int(p) <= 65535}
    with TEST_LOCK:
        # Stop removed test pages immediately
        for p in list(ACTIVE_TEST_PAGES.keys()):
            if p not in want:
                entry = ACTIVE_TEST_PAGES.pop(p)
                entry["stop"].set()
                for k in ("tcp", "udp"):
                    if entry.get(k):
                        try:
                            entry[k].close()
                        except Exception:
                            pass

        # Start newly requested test pages (if local port isn't already in use by a real app)
        for p in sorted(want):
            if p in ACTIVE_TEST_PAGES:
                continue
            stop_evt = threading.Event()
            tsock = None
            usock = None
            try:
                tsock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                tsock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                tsock.bind(("127.0.0.1", p))
                tsock.listen(16)
                tsock.settimeout(1.0)
                threading.Thread(
                    target=_tcp_test_loop,
                    args=(tsock, stop_evt, p, gateway_ip, node_name),
                    daemon=True,
                ).start()
            except OSError:
                if tsock:
                    try:
                        tsock.close()
                    except Exception:
                        pass
                tsock = None

            try:
                usock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                usock.bind(("127.0.0.1", p))
                usock.settimeout(1.0)
                threading.Thread(
                    target=_udp_test_loop,
                    args=(usock, stop_evt, p),
                    daemon=True,
                ).start()
            except OSError:
                if usock:
                    try:
                        usock.close()
                    except Exception:
                        pass
                usock = None

            if tsock or usock:
                ACTIVE_TEST_PAGES[p] = {"stop": stop_evt, "tcp": tsock, "udp": usock}


def load_env(path):
    env = {}
    if not os.path.exists(path):
        return env
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip().strip('"').strip("'")
    return env


def scan_listening_ports():
    with TEST_LOCK:
        temp_test_ports = set(ACTIVE_TEST_PAGES.keys())

    found = set()
    cmds = [["ss", "-tulpn"], ["netstat", "-tulpn"]]
    output = ""
    for cmd in cmds:
        try:
            res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=3)
            if res.returncode == 0 and res.stdout:
                output = res.stdout
                break
        except Exception:
            continue

    for line in output.splitlines():
        parts = line.split()
        if len(parts) < 5:
            continue
        p0 = parts[0].lower()
        proto = "tcp" if p0.startswith("tcp") else ("udp" if p0.startswith("udp") else "")
        if not proto:
            continue
        for candidate in parts[3:5]:
            m = re.search(r":(\d+)$", candidate)
            if m:
                port = int(m.group(1))
                if 1 <= port <= 65535 and port not in SKIP_PORTS and port not in temp_test_ports:
                    found.add((port, proto))
                break

    return [{"port": p, "proto": pr} for p, pr in sorted(found)]


def build_frpc_toml(gateway_ip, sync_data, node_token, local_pass):
    srv_port = int(sync_data.get("frp_server_port") or 20000)
    master_token = sync_data.get("frp_master_token") or ""
    node_id = sync_data.get("node_id") or "primary"
    proxies = sync_data.get("proxies") or []

    lines = [
        "# Auto-generated by Vampire Node Agent — Managed via Vampire Dashboard (:7500)",
        "# WARNING: Do NOT forward Port 2244 (In use to run the program), Port 7500 (FRP/Dashboard) or Port 20000 (IPv4 Tunnel)",
        f'serverAddr = "{gateway_ip}"',
        f"serverPort = {srv_port}",
        f'user = "{node_id}"',
        'auth.method = "token"',
        f'auth.token = "{master_token}"',
        f'metadatas.node_token = "{node_token}"',
        "",
        "transport.heartbeatInterval = 10",
        "transport.heartbeatTimeout = 30",
        "",
        "[webServer]",
        'addr = "127.0.0.1"',
        "port = 17400",
        'user = "vampire_local"',
        f'password = "{local_pass}"',
        "",
    ]

    for px in proxies:
        rport = int(px["remotePort"])
        if rport in SKIP_PORTS:
            continue
        lport = int(px.get("localPort") or rport)
        lip = px.get("localIP") or "127.0.0.1"
        ptype = px.get("type") or "tcp"
        pname = px.get("name") or f"port-{rport}-{ptype}"
        lines.extend([
            "[[proxies]]",
            f'name = "{pname}"',
            f'type = "{ptype}"',
            f'localIP = "{lip}"',
            f"localPort = {lport}",
            f"remotePort = {rport}",
            "",
        ])

    return "\n".join(lines)


def sync_once(apply_reload=True, start_listeners=False):
    env = load_env(NODE_ENV_FILE)
    gw_ip = env.get("GATEWAY_IP", "")
    token = env.get("TOKEN", "")
    dash_port = int(env.get("DASHBOARD_PORT") or 7500)
    local_pass = env.get("LOCAL_ADMIN_PASS") or "vampire_local_reload"

    if not gw_ip or not token:
        raise RuntimeError("Missing GATEWAY_IP or TOKEN in /etc/vampire/node.env")

    listening = scan_listening_ports()
    payload = json.dumps({
        "token": token,
        "hostname": socket.gethostname(),
        "listening": listening,
    }).encode("utf-8")

    req = urllib.request.Request(
        f"http://{gw_ip}:{dash_port}/api/node/sync",
        data=payload,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=5.0) as resp:
        data = json.loads(resp.read().decode("utf-8"))

    if start_listeners:
        sync_test_pages(data.get("test_pages") or [], gw_ip, data.get("node_name") or "Node")

    new_toml = build_frpc_toml(gw_ip, data, token, local_pass)
    new_hash = hashlib.sha256(new_toml.encode("utf-8")).hexdigest()

    old_hash = ""
    if os.path.exists(FRPC_TOML):
        with open(FRPC_TOML, "rb") as f:
            old_hash = hashlib.sha256(f.read()).hexdigest()

    if new_hash != old_hash:
        os.makedirs(VAMPIRE_DIR, exist_ok=True)
        tmp = FRPC_TOML + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(new_toml)
        os.replace(tmp, FRPC_TOML)
        try:
            os.chmod(FRPC_TOML, 0o600)
        except OSError:
            pass

        if apply_reload and os.path.exists(FRPC_BIN):
            is_active = subprocess.run(
                ["systemctl", "is-active", "--quiet", "vampire-node"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            ).returncode == 0
            if is_active:
                rel = subprocess.run(
                    [FRPC_BIN, "reload", "-c", FRPC_TOML],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
                if rel.returncode != 0:
                    subprocess.run(["systemctl", "restart", "vampire-node"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    return data


def setup_ssh(args):
    if len(args) > 2:
        raise ValueError("Usage: sudo vampire setup ssh [public-port] [local-port]")
    env = load_env(NODE_ENV_FILE)
    gateway = env.get("GATEWAY_IP")
    if not gateway or not env.get("TOKEN"):
        raise ValueError("Run SSH setup on an installed Vampire node.")
    base = "http://{}:{}".format(gateway, env.get("DASHBOARD_PORT", "7500"))
    headers = {"X-Vampire-Token": env["TOKEN"], "Content-Type": "application/json"}
    with urllib.request.urlopen(urllib.request.Request(base + "/api/overview", headers=headers), timeout=6) as res:
        info = json.load(res)
    node = next(iter(info["nodes"].values()))
    print(f"{node['name']} • {info['gateway']['mode']} IPv4 • Allowed ports {node['assigned_ports']}")
    raw = args[0] if args else input("Public SSH port from this assignment: ").strip()
    target = args[1] if len(args) > 1 else "22"
    if not args:
        target = input("Existing local SSH port [22]: ").strip() or "22"
    for value in (raw, target):
        if not re.fullmatch(r"[0-9]{1,5}", value) or not 1 <= int(value) <= 65535 or int(value) in SKIP_PORTS:
            raise ValueError("Choose a non-reserved port between 1 and 65535.")
    public, local = int(raw), int(target)
    try:
        with socket.create_connection(("127.0.0.1", local), timeout=4) as conn:
            with conn.makefile("rb") as stream:
                banner = stream.read(4)
            if banner != b"SSH-":
                raise ValueError("The local service did not return an SSH banner.")
    except OSError as err:
        raise ValueError(f"No SSH response on 127.0.0.1:{local}. Check sshd or specify its local port.") from err
    req = urllib.request.Request(base + "/api/ssh", headers=headers,
                                 data=json.dumps({"public": public, "local": local}).encode())
    with urllib.request.urlopen(req, timeout=8) as res:
        if not json.load(res).get("ok"):
            raise ValueError("Gateway did not confirm the SSH rule.")
    print(f"Saved TCP {public} → 127.0.0.1:{local}. Allow a node sync cycle, then test in a second terminal.")
    print(f"ssh -p {public} USER@{gateway}")


def main():
    signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
    signal.signal(signal.SIGINT, lambda *_: os._exit(0))

    if sys.argv[1:2] == ["--ssh"]:
        try:
            return setup_ssh(sys.argv[2:])
        except urllib.error.HTTPError as err:
            try:
                sys.exit(json.loads(err.read()).get("error", str(err)))
            except ValueError:
                sys.exit(str(err))
        except (OSError, ValueError, EOFError) as err:
            sys.exit(str(err))

    if "--once" in sys.argv:
        try:
            info = sync_once(apply_reload="--no-reload" not in sys.argv, start_listeners=False)
            print(json.dumps({
                "ok": True,
                "node_id": info.get("node_id"),
                "node_name": info.get("node_name"),
                "gateway_mode": info.get("gateway_mode"),
                "assigned_ports": info.get("assigned_ports"),
                "proxy_count": len(info.get("proxies") or []),
            }))
            sys.exit(0)
        except urllib.error.HTTPError as he:
            try:
                msg = json.loads(he.read().decode("utf-8")).get("error", str(he))
            except Exception:
                msg = str(he)
            print(json.dumps({"ok": False, "error": msg}))
            sys.exit(1)
        except Exception as e:
            print(json.dumps({"ok": False, "error": str(e)}))
            sys.exit(1)

    while True:
        try:
            sync_once(apply_reload=True, start_listeners=True)
        except Exception:
            pass
        time.sleep(2.5)


if __name__ == "__main__":
    main()
