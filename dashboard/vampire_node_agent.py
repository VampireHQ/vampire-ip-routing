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

from pathlib import Path
import html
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
    gateway_ip = html.escape(str(gateway_ip))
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
&bull; HTTP test port: <strong style="color:#4ade80;">{port} (TCP)</strong><br>
&bull; Gateway Endpoint: <code>{gateway_ip}:{port}</code><br>
&bull; Node: <code>{html.escape(str(node_name))}</code><br>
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
                "Cache-Control: no-store\r\n"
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
            # Acquire both sockets before serving. Never leave a partial test.
            tsock = usock = None
            try:
                tsock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                tsock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                tsock.bind(("127.0.0.1", p))
                tsock.listen(16)
                tsock.settimeout(1.0)
                usock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                usock.bind(("127.0.0.1", p))
                usock.settimeout(1.0)
            except OSError:
                for sock in (tsock, usock):
                    if sock is not None:
                        sock.close()
                continue
            ACTIVE_TEST_PAGES[p] = {"stop": stop_evt, "tcp": tsock, "udp": usock}
            threading.Thread(target=_tcp_test_loop, args=(tsock, stop_evt, p, gateway_ip, node_name), daemon=True).start()
            threading.Thread(target=_udp_test_loop, args=(usock, stop_evt, p), daemon=True).start()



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


def build_frpc_toml(gateway_ip, sync_data, node_token, local_pass, ssh22_ipv6=False):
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
        # Opt-in fix for existing gateways that always send IPv4 localhost.
        # Never create a proxy or redirect other services or custom mappings.
        if ssh22_ipv6 and ptype == "tcp" and rport == lport == 22 and lip == "127.0.0.1":
            lip = "::1"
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
    try:
        with urllib.request.urlopen(req, timeout=5.0) as resp:
            data = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as err:
        if start_listeners and err.code == 403 and json.loads(err.read()).get("revoked") is True:
            # Only an explicit token revocation withdraws an existing config.
            # Transient HTTP failures must leave healthy tunnels alone.
            sync_test_pages([],gw_ip,"")
            if os.path.exists(FRPC_TOML):
                path = Path(FRPC_TOML)
                current = path.read_text(encoding="utf-8")
                base, sep, _ = current.partition("[[proxies]]")
                if sep:
                    tmp = path.with_suffix(".revoked")
                    tmp.write_text(base,encoding="utf-8")
                    tmp.chmod(0o600)
                    os.replace(tmp,path)
                    if apply_reload:
                        subprocess.run(["systemctl","restart","vampire-node"],timeout=15,check=True)
        raise

    if start_listeners:
        sync_test_pages(data.get("test_pages") or [], gw_ip, data.get("node_name") or "Node")

    use_ipv6 = (Path(VAMPIRE_DIR) / "ssh22-ipv6").is_file()
    new_toml = build_frpc_toml(gw_ip, data, token, local_pass, ssh22_ipv6=use_ipv6)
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


def ssh_candidates(node, rules):
    """Prefer the existing SSH mapping, then unused high ports in this assignment."""
    allowed = set()
    for part in node["assigned_ports"].split(","):
        lo, _, hi = part.strip().partition("-")
        allowed.update(range(max(1, int(lo)), int(hi or lo) + 1))
    allowed.difference_update(SKIP_PORTS)
    allowed.difference_update(map(int, node.get("test_pages", [])))
    allowed.difference_update(int(p["port"]) for p in node.get("listening_ports", []) if p["proto"] == "tcp")
    previous = None
    for rule in rules:
        if rule["node_id"] != node["id"] or rule.get("proto") == "udp":
            continue
        if rule.get("service") == "ssh":
            previous = int(rule["ports"])
            continue
        if not rule.get("enabled", True):
            continue
        # Large rules only cover active listeners, already excluded above.
        spans = []
        for part in rule["ports"].split(","):
            lo, _, hi = part.partition("-")
            spans.append((max(1, int(lo)), int(hi or lo)))
        if sum(hi-lo+1 for lo, hi in spans) <= 500 + len(SKIP_PORTS):
            for lo, hi in spans:
                allowed.difference_update(range(lo, hi+1))
    if previous in allowed:
        yield previous
        allowed.remove(previous)
    for port in sorted(allowed, key=lambda p: (p < 1024, p)):
        yield port


def ssh_host_keys(host, port, diagnostics=None):
    """Fetch host public keys only, with no authentication or password input."""
    if host.startswith("-"):
        raise ValueError("Invalid gateway address.")
    family = ["-6"] if host == "::1" else ["-4"] if host == "127.0.0.1" else []
    try:
        result = subprocess.run(
            ["ssh-keyscan", *family, "-T", "4", "-p", str(port), host],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, errors="replace", timeout=8,
        )
    except FileNotFoundError as err:
        raise ValueError("Install openssh-client on the node. ssh-keyscan is missing.") from err
    except subprocess.TimeoutExpired:
        if diagnostics is not None:
            diagnostics.append("ssh-keyscan timed out")
        return set()
    keys = {tuple(line.split()[1:3]) for line in result.stdout.splitlines()
            if not line.startswith("#") and len(line.split()) >= 3}
    if not keys and diagnostics is not None:
        lines = [line for line in result.stderr.splitlines() if not line.startswith("#")]
        if lines:
            diagnostics.append(ascii(lines[-1][:180]))
        else:
            diagnostics.append(f"ssh-keyscan returned no keys (exit {result.returncode})")
    return keys


def host_public_keys():
    keys = set()
    for path in Path("/etc/ssh").glob("ssh_host_*_key.pub"):
        try:
            parts = path.read_bytes().split()[:2]
            if len(parts) == 2:
                keys.add(tuple(x.decode("ascii") for x in parts))
        except (OSError, UnicodeError):
            continue
    return keys


def local_ssh_endpoint(port):
    failures = []
    fallback = None
    for host in ("127.0.0.1", "::1"):
        details = []
        keys = ssh_host_keys(host, port, details)
        if keys:
            return host, keys
        # A key scan can fail even when sshd is listening. Require an SSH
        # identification line before using the node's public host key files.
        try:
            with socket.create_connection((host, port), timeout=3) as conn:
                with conn.makefile("rb") as stream:
                    banner = stream.readline(256)
                if banner.startswith((b"SSH-2.0-", b"SSH-1.99-")):
                    fallback = fallback or host
                    details.append("SSH answered but did not supply a key")
                else:
                    details.append("no SSH identification line")
        except OSError as err:
            details.append(str(err))
        failures.append(f"[{host}]:{port} - " + ", ".join(details))
    if fallback:
        keys = host_public_keys()
        if keys:
            print("SSH answered locally. Checking the tunnel against /etc/ssh host public keys.")
            return fallback, keys
    raise ValueError("No SSH host key on either loopback address. No changes made.\n"
                     + "\n".join(failures) + "\nCheck: sudo journalctl -u ssh -n 20 --no-pager -l")


def offer_root_password():
    if not sys.stdin.isatty():
        print("No interactive terminal. Root password unchanged.")
        return
    print("Changing the node's root password does not enable root or password login in sshd.")
    answer = input("Set a new root password on this node? [y/N] ").strip().lower()
    if answer in ("y", "yes"):
        if subprocess.run(["passwd", "root"]).returncode:
            raise ValueError("Password update failed. The SSH forwarding rule is still saved.")
    else:
        print("Root password unchanged.")


def setup_ssh(args):
    if len(args) > 2:
        raise ValueError("Usage: sudo vampire setup ssh [auto|public-port] [local-port]")
    auto = not args or args[0] == "auto"
    target = args[1] if len(args) > 1 else "22"
    for value in ([target] if auto else [args[0], target]):
        if not re.fullmatch(r"[0-9]{1,5}", value) or not 1 <= int(value) <= 65535 or int(value) in SKIP_PORTS:
            raise ValueError("Choose a non-reserved port between 1 and 65535.")
    local = int(target)
    env = load_env(NODE_ENV_FILE)
    gateway = env.get("GATEWAY_IP")
    if not gateway or not env.get("TOKEN"):
        raise ValueError("Run SSH setup on an installed Vampire node.")
    base = "http://{}:{}".format(gateway, env.get("DASHBOARD_PORT", "7500"))
    headers = {"X-Vampire-Token": env["TOKEN"], "Content-Type": "application/json"}
    with urllib.request.urlopen(urllib.request.Request(base + "/api/overview", headers=headers), timeout=6) as res:
        info = json.load(res)
    node = next(iter(info["nodes"].values()))
    print(f"{node['name']} | {info['gateway']['mode']} IPv4 | Allowed ports {node['assigned_ports']}")
    local_ip, local_keys = local_ssh_endpoint(local)
    address = "[::1]" if local_ip == "::1" else local_ip
    print(f"Local SSH answered on {address}:{local}.")
    if local_ip == "::1" and not info["gateway"].get("ssh_ipv6"):
        raise ValueError("SSH answered on IPv6 only. Update the gateway dashboard for ::1 support. No changes made.")

    candidates = ssh_candidates(node, info["rules"]) if auto else [int(args[0])]
    for attempt, public in enumerate(candidates):
        if attempt >= 32:
            raise ValueError("32 ports were unavailable. Specify a free assigned port manually.")
        req = urllib.request.Request(base + "/api/ssh", headers=headers,
                                     data=json.dumps({"public": public, "local": local, "local_ip": local_ip}).encode())
        try:
            with urllib.request.urlopen(req, timeout=8) as res:
                reply = json.load(res)
        except urllib.error.HTTPError as err:
            if err.code == 404:
                raise ValueError("Update the gateway dashboard first. Its SSH endpoint is missing.") from err
            if err.code != 400:
                raise
            message = json.loads(err.read()).get("error", str(err))
            if auto and ("unavailable" in message or "already uses" in message or "Another node service" in message):
                continue
            raise ValueError(message) from err
        rule = reply.get("rule") or {}
        if (not reply.get("ok") or rule.get("ports") != str(public) or rule.get("local_port") != local
                or rule.get("local_ip") != local_ip):
            raise ValueError("Gateway did not confirm the requested SSH mapping.")
        break
    else:
        raise ValueError("No unused TCP port in this node's assignment. Free a port or request a larger range.")

    print(f"Saved {gateway}:{public} -> {address}:{local}. Waiting for the tunnel...", flush=True)
    deadline = time.monotonic() + 30
    while True:
        details = []
        remote_keys = ssh_host_keys(gateway, public, details)
        if local_keys.intersection(remote_keys):
            break
        if time.monotonic() >= deadline:
            reason = "Host key mismatch" if remote_keys else ", ".join(details)
            raise ValueError(f"Rule saved but could not verify this node at {gateway}:{public}. {reason}. "
                             "Check the agent, tunnel and gateway firewall. Root password unchanged.")
        time.sleep(2)
    print(f"SSH host key verified. Test in a second terminal: ssh -p {public} USER@{gateway}")
    if auto:
        print(f"If root SSH login is allowed: ssh -p {public} root@{gateway}")
        offer_root_password()


def configure_ssh22(mode):
    """Use IPv6 only for an existing TCP 22 -> loopback:22 rule on this node."""
    flag = Path(VAMPIRE_DIR) / "ssh22-ipv6"
    if mode == "default":
        if flag.exists():
            flag.unlink()
        print("TCP 22 will use the dashboard target at the next sync.")
        return
    if mode != "ipv6":
        raise ValueError("Use --ssh22 ipv6 or --ssh22 default.")
    env = load_env(NODE_ENV_FILE)
    gateway = env.get("GATEWAY_IP")
    if not gateway or not env.get("TOKEN"):
        raise ValueError("Run this on the installed Vampire node.")
    keys = ssh_host_keys("::1", 22) & host_public_keys()
    if not keys:
        raise ValueError("Cannot verify [::1]:22 against /etc/ssh host public keys. No changes made.")
    flag.touch(mode=0o600)
    print("IPv6 target enabled for existing TCP 22 -> 22. Waiting for the agent and gateway...", flush=True)
    deadline = time.monotonic() + 30
    while True:
        if keys.intersection(ssh_host_keys(gateway, 22)):
            print(f"Verified this node's SSH host key through {gateway}:22.")
            return
        if time.monotonic() >= deadline:
            raise ValueError("Override saved, but gateway port 22 is unverified. Check the active port-22-tcp target and agent log.")
        time.sleep(2)


def manage_test_pages(args):
    if len(args) != 1:
        raise ValueError("Usage: sudo vampire test <port> | sudo vampire test disable")
    arg = args[0].lower()
    stop = arg == "disable"
    if not stop:
        if not re.fullmatch(r"[0-9]{1,5}", arg) or not 1 <= int(arg) <= 65535 or int(arg) in SKIP_PORTS:
            raise ValueError("Choose one unreserved port between 1 and 65535.")
        port = int(arg)
    env = load_env(NODE_ENV_FILE)
    gateway = env.get("GATEWAY_IP")
    if not gateway or not env.get("TOKEN"):
        raise ValueError("Run this command on an installed Vampire node.")
    base = "http://{}:{}".format(gateway, env.get("DASHBOARD_PORT", "7500"))

    def request(path, data=None):
        req = urllib.request.Request(base + path,
            headers={"X-Vampire-Token": env["TOKEN"], "Content-Type": "application/json"},
            data=json.dumps(data).encode() if data is not None else None)
        try:
            with urllib.request.urlopen(req, timeout=8) as response:
                return json.load(response)
        except urllib.error.HTTPError as err:
            raise ValueError(json.loads(err.read()).get("error", str(err))) from err

    if stop:
        result = request("/api/test-pages/remove", {"port":"all"})
        if not result.get("ok"):
            raise ValueError("Gateway did not confirm the stop request.")
        print("All test pages disabled for this node. Listeners stop on the next agent sync.")
        # Older gateways have a separate built-in rule. Remove only that exact ID.
        for rule in request("/api/overview").get("rules", []):
            if (rule.get("id") == "rule-success-8080" and rule.get("node_id") == "primary"
                    and rule.get("ports") == "8080"):
                request("/api/rules/delete", {"id": "rule-success-8080"})
                print("Removed the legacy Vampire 8080 test rule.")
                break
        return

    node = next(iter(request("/api/overview")["nodes"].values()))
    if port not in node.get("test_pages", []):
        try:
            with socket.socket() as tcp, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
                tcp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                tcp.bind(("127.0.0.1", port))
                tcp.listen(1)
                udp.bind(("127.0.0.1", port))
        except OSError as err:
            raise ValueError(f"Local port {port} is unavailable. Choose a free TCP and UDP port.") from err
    result = request("/api/test-pages/add", {"ports":str(port)})
    if not result.get("ok") or port not in result.get("added", []):
        raise ValueError("Gateway did not confirm the requested port.")
    print(f"Requested http://{gateway}:{port}/ - allow a few seconds for agent sync.")
    print("Stop all test pages on this node: sudo vampire test disable")


def main():
    if sys.argv[1:2] == ["--test"]:
        try:
            return manage_test_pages(sys.argv[2:])
        except (ValueError, OSError) as err:
            sys.exit(str(err))

    if sys.argv[1:2] == ["--ssh22"]:
        try:
            return configure_ssh22(sys.argv[2] if len(sys.argv) == 3 else "")
        except (OSError, ValueError) as err:
            sys.exit(str(err))

    if sys.argv[1:2] == ["--ssh"]:
        try:
            return setup_ssh(sys.argv[2:])
        except KeyboardInterrupt:
            sys.exit("SSH setup interrupted.")
        except urllib.error.HTTPError as err:
            try:
                sys.exit(json.loads(err.read()).get("error", str(err)))
            except ValueError:
                sys.exit(str(err))
        except (OSError, ValueError, EOFError) as err:
            sys.exit(str(err))

    signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
    signal.signal(signal.SIGINT, lambda *_: os._exit(0))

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
