#!/usr/bin/env python3
"""
Vampire Custom Port Management & Traffic Dashboard (Port 7500)
==============================================================
- Replaces default FRP Web UI with a multi-feature Vampire Dashboard.
- Supports TCP, UDP, and TCP+UDP port forwarding (single, mapped, range, and 0-Max 0-65535).
- Live per-port and per-node traffic & bandwidth speed monitoring.
- Enforces Dedicated IPv4 vs Shared IPv4 node port allocations (including FRP httpPlugin hook).
- Protects reserved system ports:
    * 2244  -> In use to run the program
    * 7500  -> Vampire FRP / Port Management Dashboard
    * 20000 -> IPv4 Routing Tunnel Engine
"""

import base64
import concurrent.futures
import hashlib
import hmac
import http.cookies
import json
import os
import re
import secrets
import signal
import socket
import socketserver
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer

VAMPIRE_DIR = os.environ.get("VAMPIRE_DIR", "/etc/vampire")
STATE_FILE = os.path.join(VAMPIRE_DIR, "state.json")
INTERNAL_KEY_FILE = os.path.join(VAMPIRE_DIR, "internal.key")

RESERVED_PORTS = {
    2244: "In use to run the program",
    7500: "Reserved for our FRP / Vampire Dashboard",
    17400: "Node control interface",
    17500: "Gateway control interface",
    20000: "Reserved to run the IPv4 Routing Tunnel",
}
INTERNAL_SKIP_PORTS = set(RESERVED_PORTS)
MAX_DIRECT_EXPAND = 500

STATE_LOCK = threading.RLock()
SESSIONS = {}  # token -> {"role": "admin"|"node", "node_id": str|None, "exp": float}

TRAFFIC_LOCK = threading.RLock()
PROXY_TRAFFIC = {}  # key "node_id:port:proto" -> dict
NODE_TRAFFIC = {}   # node_id -> dict
GLOBAL_TRAFFIC = {
    "total_in": 0,
    "total_out": 0,
    "in_bps": 0.0,
    "out_bps": 0.0,
    "active_conns": 0,
    "online_proxies": 0,
    "frps_online": False,
    "history": [],  # [{"ts": int, "in_bps": float, "out_bps": float}]
}
_PREV_SAMPLES = {}  # raw_proxy_name -> (ts, in_bytes, out_bytes, base_offset_in, base_offset_out)


# ==============================================================================
# PORT PARSING & VALIDATION
# ==============================================================================
def parse_port_ranges(spec, reject_explicit_reserved=True):
    """
    Parse a port specification like:
      "25565", "80,443,30000-30050", "0-65535", "0-max", "all"
    Returns: (ranges_list_of_tuples, skipped_reserved_list, is_all_max)
    Raises ValueError on invalid input or explicit reserved port usage.
    """
    if spec is None:
        raise ValueError("Port specification is required.")
    raw = str(spec).strip().lower()
    if not raw:
        raise ValueError("Port specification cannot be empty.")

    if raw in ("all", "0-max", "1-max", "0-65535", "1-65535", "*"):
        return [(1, 65535)], sorted(RESERVED_PORTS.keys()), True

    ranges = []
    skipped = set()
    is_all = False

    for part in raw.split(","):
        part = part.strip()
        if not part:
            raise ValueError("Remove empty entries between commas.")
        if part in ("all", "0-max", "1-max", "*"):
            ranges.append((1, 65535))
            skipped.update(RESERVED_PORTS.keys())
            is_all = True
            continue

        m_range = re.match(r"^(\d+)\s*-\s*(max|\d+)$", part)
        if m_range:
            start = int(m_range.group(1))
            end = 65535 if m_range.group(2) == "max" else int(m_range.group(2))
            if start < 0 or end > 65535 or start > end:
                raise ValueError(f"Invalid port range '{part}' (valid: 0-65535).")
            if start == 0 and end == 0:
                raise ValueError("Port 0 alone cannot be bound; use 0-65535 (0-Max) for all ports.")
            eff_start = 1 if start == 0 else start
            if eff_start == 1 and end == 65535:
                is_all = True
            if eff_start == end and eff_start in RESERVED_PORTS:
                if reject_explicit_reserved:
                    raise ValueError(f"WARNING: Port {eff_start} cannot be used — {RESERVED_PORTS[eff_start]}!")
                skipped.add(eff_start)
                continue
            for rp in sorted(RESERVED_PORTS.keys()):
                if eff_start <= rp <= end:
                    skipped.add(rp)
            ranges.append((eff_start, end))
        elif re.match(r"^\d+$", part):
            p = int(part)
            if p < 1 or p > 65535:
                raise ValueError(f"Port {p} out of range (1-65535).")
            if p in RESERVED_PORTS:
                if reject_explicit_reserved:
                    raise ValueError(f"WARNING: Port {p} cannot be used — {RESERVED_PORTS[p]}!")
                skipped.add(p)
                continue
            ranges.append((p, p))
        else:
            raise ValueError(f"Invalid port format '{part}'. Use e.g. 8907-9987, 25565.")

    if not ranges:
        raise ValueError("No valid ports specified.")

    # Merge overlapping/adjacent ranges
    ranges.sort()
    merged = [ranges[0]]
    for cur_s, cur_e in ranges[1:]:
        prev_s, prev_e = merged[-1]
        if cur_s <= prev_e + 1:
            merged[-1] = (prev_s, max(prev_e, cur_e))
        else:
            merged.append((cur_s, cur_e))

    if merged == [(1, 65535)]:
        is_all = True

    return merged, sorted(skipped), is_all


def port_in_ranges(port, ranges):
    if port in RESERVED_PORTS:
        return False
    for s, e in ranges:
        if s <= port <= e:
            return True
    return False


def ranges_overlap(r1, r2):
    """Return list of overlapping sample ports (excluding reserved) between two range lists."""
    conflicts = []
    for s1, e1 in r1:
        for s2, e2 in r2:
            s = max(s1, s2)
            e = min(e1, e2)
            if s <= e:
                for p in range(s, min(e + 1, s + 10)):
                    if p not in RESERVED_PORTS:
                        conflicts.append(p)
                if len(conflicts) >= 5:
                    return conflicts
    return conflicts


def count_ports_in_ranges(ranges):
    total = 0
    for s, e in ranges:
        cnt = e - s + 1
        for rp in RESERVED_PORTS:
            if s <= rp <= e:
                cnt -= 1
        total += max(0, cnt)
    return total


# ==============================================================================
# PASSWORD & AUTH HELPERS
# ==============================================================================
def hash_password(password, salt=None):
    if not salt:
        salt = secrets.token_hex(16)
    dk = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt.encode("utf-8"), 100_000)
    return salt, dk.hex()


def verify_password(password, salt, expected_hash):
    _, calc = hash_password(password, salt)
    return hmac.compare_digest(calc, expected_hash)


def ensure_internal_key():
    os.makedirs(VAMPIRE_DIR, exist_ok=True)
    if os.path.exists(INTERNAL_KEY_FILE):
        with open(INTERNAL_KEY_FILE, "r", encoding="utf-8") as f:
            k = f.read().strip()
            if k:
                return k
    k = secrets.token_hex(24)
    with open(INTERNAL_KEY_FILE, "w", encoding="utf-8") as f:
        f.write(k)
    try:
        os.chmod(INTERNAL_KEY_FILE, 0o600)
    except OSError:
        pass
    return k


# ==============================================================================
# STATE MANAGEMENT
# ==============================================================================
def default_state():
    salt, phash = hash_password("vampire123")
    default_token = secrets.token_hex(16)
    return {
        "gateway": {
            "public_ip": "127.0.0.1",
            "mode": "dedicated",  # "dedicated" | "shared"
            "bind_port": 20000,
            "dashboard_port": 7500,
            "success_port": 8080,
            "frp_internal_port": 17500,
            "frp_internal_pass": secrets.token_hex(12),
            "frp_master_token": secrets.token_hex(16),
            "admin_user": "admin",
            "admin_salt": salt,
            "admin_pass_hash": phash,
            "install_url": "https://iproute.vampirenodes.in",
            "created_at": time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime()),
        },
        "nodes": {
            "primary": {
                "id": "primary",
                "name": "Primary Node",
                "token": default_token,
                "assigned_ports": "0-65535",
                "auto_forward": True,
                "last_seen": 0,
                "client_ip": "",
                "hostname": "",
                "listening_ports": [],
                "test_pages": [],
                "created_at": time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime()),
            }
        },
        "rules": [
            {
                "id": "rule-success-8080",
                "node_id": "primary",
                "name": "Success Verification Page",
                "proto": "tcp",
                "mode": "single",
                "ports": "8080",
                "local_ip": "127.0.0.1",
                "local_port": 8080,
                "enabled": True,
                "created_at": time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime()),
            }
        ],
    }


def load_state():
    with STATE_LOCK:
        os.makedirs(VAMPIRE_DIR, exist_ok=True)
        if not os.path.exists(STATE_FILE):
            st = default_state()
            save_state(st)
            return st
        try:
            with open(STATE_FILE, "r", encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError) as err:
            raise RuntimeError(f"Unable to read {STATE_FILE}. Existing state preserved.") from err


def save_state(state):
    with STATE_LOCK:
        os.makedirs(VAMPIRE_DIR, exist_ok=True)
        tmp = STATE_FILE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(state, f, indent=2)
        os.replace(tmp, STATE_FILE)
        try:
            os.chmod(STATE_FILE, 0o600)
        except OSError:
            pass


def find_node_by_token(state, token):
    if not token:
        return None
    for node in state.get("nodes", {}).values():
        if hmac.compare_digest(str(node.get("token", "")), str(token)):
            return node
    return None


def build_desired_proxies_for_node(state, node):
    """
    Compute the exact list of proxy dicts for `frpc.toml` on `node`.
    Respects:
      - Gateway mode (dedicated vs shared)
      - Node assigned_ports
      - Reserved system ports (7500, 20000)
      - Single / mapped / range / 0-Max (0-65535) rules + auto_forward listening sockets
    """
    node_id = node["id"]
    assigned_spec = node.get("assigned_ports", "")
    if not assigned_spec.strip():
        return []

    try:
        allowed_ranges, _, _ = parse_port_ranges(assigned_spec, reject_explicit_reserved=False)
    except ValueError:
        return []

    listening = node.get("listening_ports", []) or []
    listening_tcp = {int(x["port"]) for x in listening if x.get("proto") == "tcp" and "port" in x}
    listening_udp = {int(x["port"]) for x in listening if x.get("proto") == "udp" and "port" in x}

    proxies = {}  # (remote_port, proto) -> dict

    def add_proxy(rport, proto, lip="127.0.0.1", lport=None, label=None):
        if rport in INTERNAL_SKIP_PORTS or rport < 1 or rport > 65535:
            return
        if not port_in_ranges(rport, allowed_ranges):
            return
        if (rport, proto) in proxies:
            return
        actual_lport = lport if lport else rport
        pname = label or f"port-{rport}-{proto}"
        proxies[(rport, proto)] = {
            "name": pname,
            "type": proto,
            "localIP": lip or "127.0.0.1",
            "localPort": int(actual_lport),
            "remotePort": int(rport),
        }

    # 1. Process explicit rules for this node
    for rule in sorted(state.get("rules", []), key=lambda item: item.get("mode") != "single"):
        if rule.get("node_id") != node_id or not rule.get("enabled", True):
            continue
        proto_mode = rule.get("proto", "both").lower()
        protos = ["tcp", "udp"] if proto_mode == "both" else [proto_mode]
        lip = rule.get("local_ip") or "127.0.0.1"
        spec = rule.get("ports", "")

        try:
            r_ranges, _, r_is_all = parse_port_ranges(spec, reject_explicit_reserved=False)
        except ValueError:
            continue

        total_ports = count_ports_in_ranges(r_ranges)

        if len(r_ranges) == 1 and r_ranges[0][0] == r_ranges[0][1] and not r_is_all:
            rport = r_ranges[0][0]
            lport = int(rule.get("local_port") or rport)
            for pr in protos:
                add_proxy(rport, pr, lip, lport, f"port-{rport}-{pr}")
        elif total_ports <= MAX_DIRECT_EXPAND and not r_is_all:
            # Materialize every port in the range directly
            for s, e in r_ranges:
                for p in range(s, e + 1):
                    for pr in protos:
                        add_proxy(p, pr, lip, p, f"port-{p}-{pr}")
        else:
            # 0-Max (0-65535) or large range (>500 ports):
            # Bind all active listening sockets in range immediately so FRP stays fast & lightweight
            for pr in protos:
                active_set = listening_tcp if pr == "tcp" else listening_udp
                for p in sorted(active_set):
                    if port_in_ranges(p, r_ranges):
                        add_proxy(p, pr, lip, p, f"port-{p}-{pr}")

    # 2. Always forward active built-in Test Page ports (TCP HTTP + UDP Echo)
    for tp in sorted(set(int(x) for x in (node.get("test_pages") or []) if str(x).isdigit())):
        add_proxy(tp, "tcp", "127.0.0.1", tp, f"port-{tp}-tcp")
        add_proxy(tp, "udp", "127.0.0.1", tp, f"port-{tp}-udp")

    # 3. If node has auto_forward enabled, also auto-forward active listening ports within allowed_ranges
    if node.get("auto_forward", False):
        for p in sorted(listening_tcp):
            add_proxy(p, "tcp", "127.0.0.1", p, f"port-{p}-tcp")
        for p in sorted(listening_udp):
            add_proxy(p, "udp", "127.0.0.1", p, f"port-{p}-udp")

    return [proxies[k] for k in sorted(proxies.keys())]


# ==============================================================================
# LIVE TRAFFIC MONITOR (POLLS INTERNAL FRPS API ON 127.0.0.1:17500)
# ==============================================================================
def fetch_frps_json(state, path):
    gw = state["gateway"]
    port = gw.get("frp_internal_port", 17500)
    pw = gw.get("frp_internal_pass", "")
    url = f"http://127.0.0.1:{port}{path}"
    req = urllib.request.Request(url)
    auth_raw = f"vampire_internal:{pw}".encode("utf-8")
    req.add_header("Authorization", "Basic " + base64.b64encode(auth_raw).decode("ascii"))
    with urllib.request.urlopen(req, timeout=2.0) as resp:
        return json.loads(resp.read().decode("utf-8"))


def traffic_collector_loop():
    while True:
        try:
            state = load_state()
            now = time.time()
            tcp_data = fetch_frps_json(state, "/api/proxy/tcp")
            udp_data = fetch_frps_json(state, "/api/proxy/udp")

            new_proxy_map = {}
            new_node_map = {
                nid: {"traffic_in": 0, "traffic_out": 0, "in_bps": 0.0, "out_bps": 0.0, "conns": 0, "online_proxies": 0}
                for nid in state.get("nodes", {})
            }
            tot_in = 0
            tot_out = 0
            tot_in_bps = 0.0
            tot_out_bps = 0.0
            tot_conns = 0
            online_cnt = 0

            for proto, payload in (("tcp", tcp_data), ("udp", udp_data)):
                for item in (payload or {}).get("proxies", []) or []:
                    raw_name = item.get("name", "")
                    if "." in raw_name:
                        nid, short_name = raw_name.split(".", 1)
                    else:
                        nid, short_name = "primary", raw_name

                    conf = item.get("conf") or {}
                    rport = conf.get("remotePort") or conf.get("remote_port") or 0
                    if not rport:
                        m = re.search(r"port-(\d+)-", short_name)
                        if m:
                            rport = int(m.group(1))
                    rport = int(rport or 0)

                    cur_in = int(item.get("todayTrafficIn") or 0)
                    cur_out = int(item.get("todayTrafficOut") or 0)
                    conns = int(item.get("curConns") or 0)
                    status = item.get("status") or "offline"

                    prev = _PREV_SAMPLES.get(raw_name)
                    if prev is None:
                        in_bps, out_bps = 0.0, 0.0
                        base_in, base_out = 0, 0
                    else:
                        p_ts, p_in, p_out, base_in, base_out = prev
                        dt = max(0.2, now - p_ts)
                        if cur_in < p_in:
                            base_in += p_in
                            in_bps = cur_in / dt
                        else:
                            in_bps = (cur_in - p_in) / dt
                        if cur_out < p_out:
                            base_out += p_out
                            out_bps = cur_out / dt
                        else:
                            out_bps = (cur_out - p_out) / dt

                    _PREV_SAMPLES[raw_name] = (now, cur_in, cur_out, base_in, base_out)
                    cum_in = base_in + cur_in
                    cum_out = base_out + cur_out

                    key = f"{nid}:{rport}:{proto}"
                    new_proxy_map[key] = {
                        "key": key,
                        "node_id": nid,
                        "name": short_name,
                        "port": rport,
                        "proto": proto,
                        "status": status,
                        "conns": conns,
                        "traffic_in": cum_in,
                        "traffic_out": cum_out,
                        "in_bps": round(in_bps, 1),
                        "out_bps": round(out_bps, 1),
                        "last_start": item.get("lastStartTime", ""),
                    }

                    if nid not in new_node_map:
                        new_node_map[nid] = {"traffic_in": 0, "traffic_out": 0, "in_bps": 0.0, "out_bps": 0.0, "conns": 0, "online_proxies": 0}
                    nm = new_node_map[nid]
                    nm["traffic_in"] += cum_in
                    nm["traffic_out"] += cum_out
                    nm["in_bps"] = round(nm["in_bps"] + in_bps, 1)
                    nm["out_bps"] = round(nm["out_bps"] + out_bps, 1)
                    nm["conns"] += conns
                    if status == "online":
                        nm["online_proxies"] += 1
                        online_cnt += 1

                    tot_in += cum_in
                    tot_out += cum_out
                    tot_in_bps += in_bps
                    tot_out_bps += out_bps
                    tot_conns += conns

            with TRAFFIC_LOCK:
                PROXY_TRAFFIC.clear()
                PROXY_TRAFFIC.update(new_proxy_map)
                NODE_TRAFFIC.clear()
                NODE_TRAFFIC.update(new_node_map)
                GLOBAL_TRAFFIC["total_in"] = tot_in
                GLOBAL_TRAFFIC["total_out"] = tot_out
                GLOBAL_TRAFFIC["in_bps"] = round(tot_in_bps, 1)
                GLOBAL_TRAFFIC["out_bps"] = round(tot_out_bps, 1)
                GLOBAL_TRAFFIC["active_conns"] = tot_conns
                GLOBAL_TRAFFIC["online_proxies"] = online_cnt
                GLOBAL_TRAFFIC["frps_online"] = True
                hist = GLOBAL_TRAFFIC["history"]
                hist.append({"ts": int(now), "in_bps": round(tot_in_bps, 1), "out_bps": round(tot_out_bps, 1)})
                if len(hist) > 60:
                    del hist[:-60]
        except Exception:
            with TRAFFIC_LOCK:
                GLOBAL_TRAFFIC["frps_online"] = False
                GLOBAL_TRAFFIC["in_bps"] = 0.0
                GLOBAL_TRAFFIC["out_bps"] = 0.0

        time.sleep(1.5)


# ==============================================================================
# EMBEDDED VAMPIRE DASHBOARD FRONTEND (SPA)
# ==============================================================================
DASHBOARD_HTML = r"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Vampire Dashboard — Port Management &amp; Live Traffic</title>
  <link rel="preconnect" href="https://fonts.googleapis.com">
  <link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
  <link href="https://fonts.googleapis.com/css2?family=Outfit:wght@300;400;500;600;700;800&family=JetBrains+Mono:wght@400;500;600;700&display=swap" rel="stylesheet">
  <style>
    *, *::before, *::after { box-sizing: border-box; margin: 0; padding: 0; }
    :root {
      --bg: #07070c;
      --bg2: #0d0d17;
      --card: rgba(15, 15, 26, 0.94);
      --border: rgba(168, 85, 247, 0.24);
      --border-h: rgba(168, 85, 247, 0.55);
      --purple: #a855f7;
      --purple-d: #7e22ce;
      --crimson: #f43f5e;
      --cyan: #06b6d4;
      --green: #22c55e;
      --amber: #f59e0b;
      --text: #f1f5f9;
      --muted: #94a3b8;
      --dim: #64748b;
      --mono: 'JetBrains Mono', monospace;
    }
    body {
      background: var(--bg);
      color: var(--text);
      font-family: 'Outfit', sans-serif;
      min-height: 100vh;
      line-height: 1.5;
      overflow-x: hidden;
    }
    body::before {
      content: "";
      position: fixed;
      top: -220px; left: 50%;
      transform: translateX(-50%);
      width: 1100px; height: 700px;
      background: radial-gradient(ellipse at 50% 20%, rgba(168,85,247,0.18) 0%, rgba(244,63,94,0.08) 45%, transparent 70%);
      pointer-events: none; z-index: 0;
    }
    .wrap { position: relative; z-index: 1; max-width: 1240px; margin: 0 auto; padding: 24px 18px 70px; }

    /* Reserved Port Warning Banner */
    .warn-banner {
      background: linear-gradient(90deg, rgba(245,158,11,0.14), rgba(244,63,94,0.13));
      border: 1px solid rgba(245,158,11,0.5);
      border-radius: 16px;
      padding: 14px 20px;
      margin-bottom: 20px;
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 14px;
      flex-wrap: wrap;
      box-shadow: 0 10px 30px -10px rgba(245,158,11,0.2);
    }
    .warn-left { display: flex; align-items: center; gap: 12px; }
    .warn-icon {
      width: 38px; height: 38px; border-radius: 10px;
      background: rgba(245,158,11,0.2); border: 1px solid rgba(245,158,11,0.5);
      display: flex; align-items: center; justify-content: center;
      font-size: 1.25rem; flex-shrink: 0;
    }
    .warn-title { font-weight: 700; color: #fde68a; font-size: 0.95rem; }
    .warn-sub { font-size: 0.84rem; color: #fed7aa; }
    .warn-pills { display: flex; gap: 8px; flex-wrap: wrap; }
    .warn-pill {
      font-family: var(--mono); font-size: 0.78rem; font-weight: 700;
      padding: 6px 12px; border-radius: 999px;
      background: rgba(0,0,0,0.45); border: 1px solid rgba(244,63,94,0.5); color: #fda4af;
    }

    /* Login View */
    #login-view {
      max-width: 450px; margin: 55px auto;
      background: var(--card); border: 1px solid var(--border);
      border-radius: 24px; padding: 36px 32px;
      box-shadow: 0 30px 70px -15px rgba(0,0,0,0.85);
    }
    .brand { text-align: center; margin-bottom: 24px; }
    .brand h1 {
      font-size: 2rem; font-weight: 800;
      background: linear-gradient(135deg, #fff 20%, #c084fc 65%, #f43f5e 100%);
      -webkit-background-clip: text; -webkit-text-fill-color: transparent;
    }
    .brand p { color: var(--muted); font-size: 0.9rem; margin-top: 4px; }
    .auth-tabs {
      display: grid; grid-template-columns: 1fr 1fr; gap: 6px;
      background: #05050a; padding: 5px; border-radius: 12px;
      border: 1px solid rgba(255,255,255,0.07); margin-bottom: 20px;
    }
    .auth-tab {
      background: transparent; border: none; color: var(--muted);
      padding: 8px; border-radius: 9px; font-family: inherit;
      font-weight: 600; font-size: 0.85rem; cursor: pointer;
    }
    .auth-tab.active { background: var(--purple-d); color: #fff; }

    /* Topbar */
    .topbar {
      display: flex; align-items: center; justify-content: space-between;
      gap: 16px; flex-wrap: wrap; margin-bottom: 22px;
      background: var(--card); border: 1px solid var(--border);
      padding: 16px 22px; border-radius: 20px;
    }
    .topbar-left { display: flex; align-items: center; gap: 14px; flex-wrap: wrap; }
    .topbar-title {
      font-size: 1.45rem; font-weight: 800;
      background: linear-gradient(135deg, #fff 25%, #c084fc 75%, #38bdf8 100%);
      -webkit-background-clip: text; -webkit-text-fill-color: transparent;
    }
    .badge {
      display: inline-flex; align-items: center; gap: 7px;
      padding: 5px 12px; border-radius: 999px; font-size: 0.76rem;
      font-weight: 700; text-transform: uppercase; letter-spacing: 0.5px;
    }
    .badge-green { background: rgba(34,197,94,0.15); border: 1px solid rgba(34,197,94,0.4); color: #4ade80; }
    .badge-purple { background: rgba(168,85,247,0.16); border: 1px solid rgba(168,85,247,0.42); color: #d8b4fe; }
    .badge-cyan { background: rgba(6,182,212,0.15); border: 1px solid rgba(6,182,212,0.4); color: #67e8f9; }
    .badge-red { background: rgba(244,63,94,0.16); border: 1px solid rgba(244,63,94,0.4); color: #fda4af; }
    .dot { width: 8px; height: 8px; border-radius: 50%; background: currentColor; box-shadow: 0 0 8px currentColor; }

    /* Stats Grid */
    .stats-grid {
      display: grid; grid-template-columns: repeat(auto-fit, minmax(210px, 1fr));
      gap: 14px; margin-bottom: 22px;
    }
    .stat-card {
      background: var(--card); border: 1px solid var(--border);
      border-radius: 18px; padding: 18px 20px;
    }
    .stat-label { font-size: 0.78rem; text-transform: uppercase; letter-spacing: 0.6px; color: var(--muted); font-weight: 600; }
    .stat-val { font-family: var(--mono); font-size: 1.55rem; font-weight: 700; margin-top: 6px; color: #fff; }
    .stat-sub { font-size: 0.8rem; color: var(--dim); margin-top: 4px; font-family: var(--mono); }

    /* Navigation Tabs */
    .nav-tabs { display: flex; gap: 10px; margin-bottom: 20px; flex-wrap: wrap; }
    .nav-btn {
      background: rgba(15,15,26,0.85); border: 1px solid var(--border);
      color: var(--muted); padding: 10px 20px; border-radius: 12px;
      font-family: inherit; font-size: 0.92rem; font-weight: 600; cursor: pointer;
      transition: all 0.2s;
    }
    .nav-btn:hover { border-color: var(--border-h); color: #fff; }
    .nav-btn.active { background: var(--purple-d); border-color: var(--purple); color: #fff; box-shadow: 0 6px 20px rgba(126,34,206,0.45); }

    /* Cards & Forms */
    .card {
      background: var(--card); border: 1px solid var(--border);
      border-radius: 20px; padding: 24px; margin-bottom: 20px;
    }
    .card-header {
      display: flex; align-items: center; justify-content: space-between;
      gap: 12px; flex-wrap: wrap; margin-bottom: 18px;
      padding-bottom: 12px; border-bottom: 1px solid rgba(255,255,255,0.07);
    }
    .card-title { font-size: 1.15rem; font-weight: 700; color: #fff; }
    .form-grid {
      display: grid; grid-template-columns: repeat(auto-fit, minmax(160px, 1fr));
      gap: 12px; align-items: end;
    }
    .field { display: flex; flex-direction: column; gap: 6px; }
    .field label { font-size: 0.78rem; font-weight: 600; color: var(--muted); text-transform: uppercase; letter-spacing: 0.5px; }
    input, select {
      background: #05050b; border: 1px solid rgba(168,85,247,0.28);
      color: #fff; padding: 10px 13px; border-radius: 10px;
      font-family: inherit; font-size: 0.9rem; outline: none; width: 100%;
    }
    input:focus, select:focus { border-color: var(--purple); box-shadow: 0 0 0 3px rgba(168,85,247,0.18); }
    .mono-input { font-family: var(--mono); font-size: 0.86rem; }

    .btn {
      background: var(--purple-d); color: #fff; border: none;
      padding: 10px 18px; border-radius: 10px; font-family: inherit;
      font-weight: 600; font-size: 0.88rem; cursor: pointer;
      transition: all 0.18s; display: inline-flex; align-items: center; justify-content: center; gap: 7px;
    }
    .btn:hover { background: var(--purple); transform: translateY(-1px); }
    .btn-green { background: #15803d; }
    .btn-green:hover { background: #16a34a; }
    .btn-crimson { background: rgba(244,63,94,0.18); border: 1px solid rgba(244,63,94,0.45); color: #fda4af; }
    .btn-crimson:hover { background: #e11d48; color: #fff; }
    .btn-outline { background: rgba(255,255,255,0.04); border: 1px solid rgba(255,255,255,0.14); color: #e2e8f0; }
    .btn-outline:hover { background: rgba(168,85,247,0.16); border-color: var(--purple); }
    .btn-sm { padding: 6px 12px; font-size: 0.78rem; border-radius: 8px; }

    /* Quick 0-Max Bar */
    .quick-bar {
      display: flex; align-items: center; justify-content: space-between;
      gap: 12px; flex-wrap: wrap;
      background: rgba(168,85,247,0.08); border: 1px solid rgba(168,85,247,0.28);
      border-radius: 14px; padding: 14px 18px; margin-bottom: 18px;
    }
    .quick-actions { display: flex; gap: 8px; flex-wrap: wrap; }

    /* Tables */
    .table-wrap { overflow-x: auto; }
    table { width: 100%; border-collapse: collapse; font-size: 0.88rem; }
    th {
      text-align: left; padding: 11px 12px; color: var(--muted);
      font-size: 0.75rem; text-transform: uppercase; letter-spacing: 0.6px;
      border-bottom: 1px solid rgba(255,255,255,0.08);
    }
    td { padding: 12px; border-bottom: 1px solid rgba(255,255,255,0.05); vertical-align: middle; }
    tr:hover td { background: rgba(255,255,255,0.02); }
    .mono { font-family: var(--mono); }

    /* Bandwidth SVG Chart */
    .chart-box {
      background: #05050b; border: 1px solid rgba(168,85,247,0.2);
      border-radius: 14px; padding: 14px; height: 155px; position: relative;
    }
    .chart-legend {
      display: flex; gap: 18px; font-size: 0.8rem; color: var(--muted); margin-bottom: 6px;
    }
    .alert-msg {
      padding: 11px 15px; border-radius: 10px; font-size: 0.86rem; margin-bottom: 14px; display: none;
    }
    .alert-err { background: rgba(244,63,94,0.16); border: 1px solid rgba(244,63,94,0.5); color: #fecdd3; display: block; }
    .alert-ok { background: rgba(34,197,94,0.15); border: 1px solid rgba(34,197,94,0.45); color: #bbf7d0; display: block; }

    .cmd-snippet {
      background: #040409; border: 1px solid rgba(168,85,247,0.3);
      border-radius: 10px; padding: 10px 12px; font-family: var(--mono);
      font-size: 0.78rem; color: #e2e8f0; word-break: break-all; margin-top: 8px;
    }
    .hidden { display: none !important; }
    :root { color-scheme:dark; --bg:#080d17; --card:#101929; --border:#29364d; --muted:#adbbd1; --dim:#93a7c4; --cyan:#5ce1db; }
    body::before { background:radial-gradient(ellipse,#30245760,transparent 70%); }
    .card,.stat-card,.topbar { border-radius:15px; box-shadow:0 6px 20px #03061030; }
    .stat-card { background:linear-gradient(120deg,#17233a,#101929); }
    .quick-bar { background:#13283a; border-color:#24516a; }
    input,select { min-width:0; background:#090f1d; border-color:#354564; }
    .field { min-width:0; }
    .field label, th { letter-spacing:.07em; font-size:.73rem; }
    th { background:#162238; }
    :focus-visible { outline:3px solid #65e7da; outline-offset:3px; }
    .hint { font-size:.86rem; color:var(--muted); overflow-wrap:anywhere; }
    .port-dialog { margin:auto; width:min(460px,94vw); padding:24px; color:var(--text); background:var(--card); border:1px solid #475877; border-radius:18px; }
    .port-dialog::backdrop { background:#020617cc; backdrop-filter:blur(4px); }
    .port-dialog form { display:grid; gap:16px; }
    .port-dialog .quick-actions { justify-content:flex-end; }
    .port-dialog h2 { font-size:1.25rem; overflow-wrap:anywhere; }
    .preview { color:var(--cyan); font-size:.88rem; }
    .port-types { margin:0 0 16px; }
    .port-types [aria-pressed="true"] { background:#244359; color:#91fff0; border-color:#54dccb; }
    #create-port-form .form-grid { grid-template-columns:repeat(auto-fit,minmax(min(215px,100%),1fr)); }
    .preview.invalid { color:#fda4af; }
    #global-msg { position:sticky; top:10px; z-index:8; backdrop-filter:blur(20px); }
    @media(max-width:640px) {
      .wrap { padding:12px 10px 40px; }
      .card,.topbar,.stat-card,.quick-bar { padding:14px; }
      .form-grid { grid-template-columns:1fr; }
      .stats-grid { grid-template-columns:repeat(2,minmax(0,1fr)); gap:8px; }
      .stat-card { overflow-wrap:anywhere; }
      .quick-actions .btn { flex:1; }
      .card-header>div { flex-wrap:wrap; max-width:100%; }
      input,select { font-size:16px; }
    }
  </style>
</head>
<body>
  <div class="wrap">
    <!-- ALWAYS-VISIBLE WARNING SIGN FOR PORTS 2244, 7500 & 20000 -->
    <div class="warn-banner">
      <div class="warn-left">
        <div class="warn-icon">⚠️</div>
        <div>
          <div class="warn-title">Protected ports</div>
          <div class="warn-sub">Ranges automatically skip 2244, 7500, 17400, 17500 and 20000.</div>
        </div>
      </div>
    </div>

    <!-- LOGIN VIEW -->
    <div id="login-view" class="hidden">
      <div class="brand">
        <h1>🦇 Vampire Dashboard</h1>
        <p>Port Management, 0&ndash;Max TCP/UDP Routing &amp; Live Traffic</p>
      </div>
      <div class="auth-tabs">
        <button class="auth-tab active" id="tab-admin-login" onclick="setAuthMode('admin')">Hosting Admin</button>
        <button class="auth-tab" id="tab-node-login" onclick="setAuthMode('node')">Node Token</button>
      </div>
      <div id="login-err" class="alert-msg"></div>
      <form onsubmit="doLogin(event)">
        <div id="admin-login-fields">
          <div class="field" style="margin-bottom:14px;">
            <label>Dashboard Username</label>
            <input type="text" id="login-user" autocomplete="username" placeholder="Enter gateway username">
          </div>
          <div class="field" style="margin-bottom:18px;">
            <label>Dashboard Password</label>
            <input type="password" id="login-pass" autocomplete="current-password" placeholder="Enter gateway password">
          </div>
        </div>
        <div id="node-login-fields" class="hidden">
          <div class="field" style="margin-bottom:18px;">
            <label>Node Secret Token</label>
            <input type="password" id="login-token" class="mono-input" placeholder="Paste your Node Token">
          </div>
        </div>
        <button type="submit" class="btn" style="width:100%; padding:12px;">Sign In to Vampire Dashboard</button>
      </form>
    </div>

    <!-- MAIN APP VIEW -->
    <div id="app-view" class="hidden">
      <div class="topbar">
        <div class="topbar-left">
          <span class="topbar-title">🦇 Vampire Control Center</span>
          <span class="badge badge-green" id="engine-badge"><span class="dot"></span>Tunnel Online</span>
          <span class="badge badge-purple" id="mode-badge">Dedicated IPv4</span>
          <span class="badge badge-cyan mono" id="ip-badge">0.0.0.0</span>
        </div>
        <div style="display:flex; gap:10px; align-items:center;">
          <a id="success-page-link" href="#" target="_blank" class="btn btn-outline btn-sm">Success Page (:8080)</a>
          <button class="btn btn-crimson btn-sm" onclick="doLogout()">Logout</button>
        </div>
      </div>

      <!-- LIVE STATS OVERVIEW -->
      <div class="stats-grid">
        <div class="stat-card">
          <div class="stat-label">Live Download (Traffic In)</div>
          <div class="stat-val" id="stat-in-speed">0 B/s</div>
          <div class="stat-sub">Total In: <span id="stat-in-total">0 B</span></div>
        </div>
        <div class="stat-card">
          <div class="stat-label">Live Upload (Traffic Out)</div>
          <div class="stat-val" id="stat-out-speed">0 B/s</div>
          <div class="stat-sub">Total Out: <span id="stat-out-total">0 B</span></div>
        </div>
        <div class="stat-card">
          <div class="stat-label">Active Connections</div>
          <div class="stat-val" id="stat-conns">0</div>
          <div class="stat-sub">Live TCP + UDP Sessions</div>
        </div>
        <div class="stat-card">
          <div class="stat-label">Active Forwarded Ports</div>
          <div class="stat-val" id="stat-proxies">0</div>
          <div class="stat-sub" id="stat-nodes-sub">Nodes Connected: 0</div>
        </div>
      </div>

      <!-- NAVIGATION TABS -->
      <div class="nav-tabs">
        <button class="nav-btn active" id="nav-ports" onclick="switchTab('ports')">⚡ Port Forwarding &amp; Live Traffic</button>
        <button class="nav-btn" id="nav-checker" onclick="switchTab('checker')">🔍 Port Checker &amp; Test Pages</button>
        <button class="nav-btn" id="nav-nodes" onclick="switchTab('nodes')">🖥️ IPv4 Sharing &amp; Node Allocation</button>
        <button class="nav-btn" id="nav-settings" onclick="switchTab('settings')">⚙️ Gateway Settings</button>
      </div>

      <div id="global-msg" class="alert-msg"></div>

      <!-- TAB 1: PORT MANAGEMENT & PER-PORT TRAFFIC -->
      <div id="panel-ports">
        <!-- LIVE BANDWIDTH GRAPH -->
        <div class="card">
          <div class="card-header" style="margin-bottom:10px;">
            <div class="card-title">📈 Real-Time Bandwidth Monitor</div>
            <div class="chart-legend">
              <span><strong style="color:#38bdf8;">●</strong> Traffic In (Download)</span>
              <span><strong style="color:#c084fc;">●</strong> Traffic Out (Upload)</span>
            </div>
          </div>
          <div class="chart-box">
            <svg id="bw-svg" width="100%" height="120" viewBox="0 0 800 120" preserveAspectRatio="none">
              <polyline id="poly-in" fill="rgba(56,189,248,0.12)" stroke="#38bdf8" stroke-width="2.2" points="0,120 800,120"></polyline>
              <polyline id="poly-out" fill="rgba(192,132,252,0.12)" stroke="#c084fc" stroke-width="2.2" points="0,120 800,120"></polyline>
            </svg>
          </div>
        </div>

        <!-- ADD PORT / 0-MAX FORWARDING -->
        <div class="card">
          <div class="card-header">
            <div>
              <div class="card-title">Port forwarding</div>
              <div class="hint" id="active-ports"></div>
            </div>
            <button class="btn btn-outline btn-sm" onclick="openSSH()">Set up SSH</button>
          </div>
          <div class="quick-bar">
            <div>
              <strong>Forward all assigned ports</strong>
              <div class="hint">Ranges above 500 usable ports follow active listeners.</div>
            </div>
            <div class="quick-actions">
              <button class="btn btn-outline btn-sm" onclick="quickZeroMax('tcp')">TCP</button>
              <button class="btn btn-outline btn-sm" onclick="quickZeroMax('udp')">UDP</button>
              <button class="btn btn-green btn-sm" onclick="quickZeroMax('both')">TCP + UDP</button>
            </div>
          </div>

          <form id="create-port-form" onsubmit="addRule(event)">
            <div class="quick-actions port-types" role="group" aria-label="Port format">
              <button type="button" class="btn btn-outline btn-sm" aria-pressed="true" onclick="portMode('single')">Single port</button>
              <button type="button" class="btn btn-outline btn-sm" aria-pressed="false" onclick="portMode('range')">Port range</button>
              <button type="button" class="btn btn-outline btn-sm" aria-pressed="false" onclick="portMode('list')">Custom list</button>
            </div>
            <div class="form-grid">
              <div class="field" id="rule-node-wrap">
                <label>Target Node</label>
                <select id="rule-node" onchange="showAssignment()"></select>
              </div>
              <div class="field">
                <label>Rule Label</label>
                <input type="text" id="rule-name" placeholder="e.g. Minecraft, Web, Game">
              </div>
              <div class="field">
                <label>Protocol</label>
                <select id="rule-proto">
                  <option value="both">TCP + UDP (Both)</option>
                  <option value="tcp">TCP Only</option>
                  <option value="udp">UDP Only</option>
                </select>
              </div>
              <div class="field">
                <label id="public-label" for="rule-ports">Public port</label>
                <input required type="number" min="1" max="65535" id="rule-ports" class="mono-input" placeholder="8907" oninput="updatePortPreview()">
              </div>
              <div class="field hidden" id="end-field">
                <label for="rule-end">End port (inclusive)</label>
                <input type="number" min="1" max="65535" id="rule-end" class="mono-input" placeholder="9987" disabled required oninput="updatePortPreview()">
              </div>
              <div class="field">
                <label>Local Target IP</label>
                <input type="text" id="rule-lip" class="mono-input" value="127.0.0.1">
              </div>
              <div class="field">
                <label>Local Port (Optional Map)</label>
                <input type="number" min="1" max="65535" id="rule-lport" class="mono-input" placeholder="Same as Public">
              </div>
              <div class="field">
                <button id="create-port" type="submit" class="btn" style="width:100%;">Create port</button>
              </div>
            </div>
            <div id="port-input-warn" aria-live="polite" class="alert-msg" style="margin-top:12px; margin-bottom:0;"></div>
          </form>
        </div>

        <!-- CONFIGURED PORT FORWARDING RULES -->
        <div class="card">
          <div class="card-header">
            <div class="card-title">📋 Configured Port Rules</div>
            <div style="font-size:0.82rem; color:var(--muted);" id="assigned-summary"></div>
          </div>
          <div class="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>Name</th>
                  <th>Node</th>
                  <th>Protocol</th>
                  <th>Public Port(s)</th>
                  <th>Local Target</th>
                  <th>State</th>
                  <th>Actions</th>
                </tr>
              </thead>
              <tbody id="rules-tbody"></tbody>
            </table>
          </div>
        </div>

        <!-- PER-PORT LIVE TRAFFIC TABLE -->
        <div class="card">
          <div class="card-header">
            <div class="card-title">📡 Live Per-Port Traffic &amp; Connections (TCP &amp; UDP)</div>
            <input type="text" id="traffic-filter" placeholder="Filter by port, protocol, or node..." style="max-width:260px; padding:7px 12px; font-size:0.83rem;" oninput="renderTrafficTable()">
          </div>
          <div class="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>Port</th>
                  <th>Protocol</th>
                  <th>Node</th>
                  <th>Status</th>
                  <th>Connections</th>
                  <th>Live In Speed</th>
                  <th>Live Out Speed</th>
                  <th>Total Traffic In</th>
                  <th>Total Traffic Out</th>
                </tr>
              </thead>
              <tbody id="traffic-tbody"></tbody>
            </table>
          </div>
        </div>
      </div>

      <!-- TAB 1.5: PORT CHECKER & BUILT-IN VERIFICATION TEST PAGES -->
      <div id="panel-checker" class="hidden">
        <div class="card">
          <div class="card-header">
            <div>
              <div class="card-title">🔍 End-to-End Port Forwarding Checker (TCP &amp; UDP)</div>
              <div style="font-size:0.84rem; color:var(--muted); margin-top:3px;">
                Verify whether every forwarded port is bound on the Gateway AND reachable all the way to your Node server.
              </div>
            </div>
            <button class="btn btn-green btn-sm" onclick="runPortCheck('')">🔍 Check All Forwarded Ports</button>
          </div>

          <form onsubmit="event.preventDefault(); runPortCheck(document.getElementById('check-ports-input').value);">
            <div class="form-grid">
              <div class="field" id="checker-node-wrap">
                <label>Target Node</label>
                <select id="checker-node"></select>
              </div>
              <div class="field" style="grid-column: span 2;">
                <label>Custom Port(s) or Range to Check (Leave blank to test all active ports)</label>
                <input type="text" id="check-ports-input" class="mono-input" placeholder="e.g. 8080, 25565, 24627, 30000-30005">
              </div>
              <div class="field">
                <button type="submit" class="btn" id="btn-run-check" style="width:100%;">Run Live Port Probe</button>
              </div>
            </div>
          </form>

          <div class="table-wrap" style="margin-top:18px;">
            <table>
              <thead>
                <tr>
                  <th>Public Port</th>
                  <th>Node</th>
                  <th>Gateway Tunnel</th>
                  <th>Node Local Listener</th>
                  <th>End-to-End Status &amp; Latency</th>
                  <th>Quick Test / Open</th>
                </tr>
              </thead>
              <tbody id="checker-tbody">
                <tr><td colspan="6" style="text-align:center;color:var(--muted);">Click <strong>Check All Forwarded Ports</strong> above to test every port end-to-end.</td></tr>
              </tbody>
            </table>
          </div>
        </div>

        <div class="card">
          <div class="card-header">
            <div>
              <div class="card-title">🌐 Built-in Port Test Pages (Visual Browser &amp; UDP Echo Verification)</div>
              <div style="font-size:0.84rem; color:var(--muted); margin-top:3px;">
                No app running on a port yet? Spin up an instant <strong>Vampire Port Verification Webpage</strong> + <strong>UDP Echo Responder</strong> on your Node so you can open <code class="mono">http://GATEWAY_IP:PORT</code> in your browser to prove forwarding works!
              </div>
            </div>
            <button class="btn btn-crimson btn-sm" onclick="removeTestPage('all')">Stop All Test Pages</button>
          </div>

          <form onsubmit="addTestPages(event)">
            <div class="form-grid">
              <div class="field" style="grid-column: span 2;">
                <label>Port(s) or Small Range to Host Test Page On (Max 25 at once)</label>
                <input type="text" id="tp-ports-input" class="mono-input" placeholder="e.g. 3000, 5000, 9000 or 30000-30005" required>
              </div>
              <div class="field">
                <button type="submit" class="btn btn-green" style="width:100%;">🌐 Launch Live Test Page(s)</button>
              </div>
            </div>
          </form>

          <div class="table-wrap" style="margin-top:18px;">
            <table>
              <thead>
                <tr>
                  <th>Port</th>
                  <th>Node</th>
                  <th>Live Browser URL</th>
                  <th>Protocols Active</th>
                  <th>Action</th>
                </tr>
              </thead>
              <tbody id="testpages-tbody"></tbody>
            </table>
          </div>
        </div>
      </div>

      <!-- TAB 2: SHARED / DEDICATED IPv4 & NODE MANAGEMENT (ADMIN) -->
      <div id="panel-nodes" class="hidden">
        <div class="card">
          <div class="card-header">
            <div>
              <div class="card-title">🌐 Gateway IPv4 Routing Mode</div>
              <div style="font-size:0.84rem; color:var(--muted); margin-top:3px;">
                Dedicated IPv4 serves one node. To share this IP, assign the primary node a smaller range first, then select Shared IPv4. Switching modes keeps existing limits.
              </div>
            </div>
            <div style="display:flex; gap:8px;">
              <button class="btn btn-outline btn-sm" id="btn-mode-dedicated" onclick="setGatewayMode('dedicated')">Dedicated IPv4</button>
              <button class="btn btn-outline btn-sm" id="btn-mode-shared" onclick="setGatewayMode('shared')">Shared IPv4</button>
            </div>
          </div>

          <form id="new-node-form" onsubmit="createNode(event)">
            <div id="new-preview" class="preview" aria-live="polite"></div>
            <div class="form-grid">
              <div class="field">
                <label>New Node Name</label>
                <input type="text" id="new-node-name" placeholder="e.g. Customer-MC-01">
              </div>
              <div class="field">
                <label>Assigned Ports (TCP &amp; UDP)</label>
                <input type="text" id="new-node-ports" class="mono-input" placeholder="8907-9987, 25565" required oninput="preview(this.value, 'new-preview')">
              </div>
              <div class="field">
                <label>Auto-Forward Open Ports</label>
                <select id="new-node-auto">
                  <option value="true">Enabled (Auto-Sync)</option>
                  <option value="false">Manual Rules Only</option>
                </select>
              </div>
              <div class="field">
                <button type="submit" class="btn btn-green">Create Node &amp; Assign Ports</button>
              </div>
            </div>
          </form>
        </div>

        <div class="card">
          <div class="card-header">
            <div class="card-title">🖥️ Registered Nodes &amp; Port Allocations</div>
          </div>
          <div class="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>Node</th>
                  <th>Status &amp; Host</th>
                  <th>Assigned Ports</th>
                  <th>Auto-Sync</th>
                  <th>Live Traffic</th>
                  <th>1-Command Node Connect &amp; Actions</th>
                </tr>
              </thead>
              <tbody id="nodes-tbody"></tbody>
            </table>
          </div>
        </div>
      </div>

      <!-- TAB 3: SETTINGS (ADMIN) -->
      <div id="panel-settings" class="hidden">
        <div class="card" style="max-width:560px;">
          <div class="card-header">
            <div class="card-title">🔐 Update Dashboard Credentials</div>
          </div>
          <form onsubmit="updateCredentials(event)">
            <div class="field" style="margin-bottom:14px;">
              <label>New Admin Username</label>
              <input type="text" id="set-user" required>
            </div>
            <div class="field" style="margin-bottom:18px;">
              <label>New Admin Password</label>
              <input type="password" id="set-pass" placeholder="Enter new strong password" required>
            </div>
            <button type="submit" class="btn">Save Dashboard Login</button>
          </form>
        </div>
      </div>
    </div>
  </div>

  <dialog class="port-dialog" id="allocation" aria-labelledby="allocation-title">
    <form onsubmit="saveAssignment(event)">
      <h2 id="allocation-title"></h2>
      <div class="field">
        <label for="allocation-spec">TCP and UDP ports</label>
        <input id="allocation-spec" class="mono-input" required placeholder="8907-9987, 25565" oninput="preview(this.value,'allocation-preview')">
      </div>
      <div class="hint">Enter a single port, an inclusive range such as 8907-9987, or a comma-separated list. Ports outside the new limits will stop forwarding.</div>
      <div id="allocation-preview" aria-live="polite" class="preview"></div>
      <div class="quick-actions">
        <button type="button" class="btn btn-outline" onclick="this.closest('dialog').close()">Cancel</button>
        <button class="btn">Save assignment</button>
      </div>
    </form>
  </dialog>
  <dialog class="port-dialog" id="ssh-dialog" aria-labelledby="ssh-title">
    <form onsubmit="saveSSH(event)">
      <h2 id="ssh-title">Forward SSH</h2>
      <p class="hint" id="ssh-assignment"></p>
      <div class="form-grid">
        <div class="field"><label for="ssh-public">Public port</label><input id="ssh-public" type="number" required min="1" max="65535" placeholder="8907"></div>
        <div class="field"><label for="ssh-local">Local SSH port</label><input id="ssh-local" type="number" required min="1" max="65535" value="22"></div>
      </div>
      <p class="hint">Use an existing SSH listener on the node. Saving replaces its previous SSH mapping. Other forwarding rules and automatic forwarding still apply.</p>
      <div class="preview" role="alert" id="ssh-error"></div>
      <div class="quick-actions">
        <button class="btn btn-outline" type="button" onclick="this.closest('dialog').close()">Cancel</button>
        <button class="btn">Save SSH rule</button>
      </div>
    </form>
  </dialog>
  <script>
    let authMode = 'admin';
    let appData = null;
    let pollTimer = null;

    function fmtBytes(b) {
      b = Number(b || 0);
      if (b < 1024) return b.toFixed(0) + ' B';
      const units = ['KB', 'MB', 'GB', 'TB'];
      let i = -1;
      do { b /= 1024; i++; } while (b >= 1024 && i < units.length - 1);
      return b.toFixed(b >= 100 ? 0 : b >= 10 ? 1 : 2) + ' ' + units[i];
    }

    function fmtSpeed(bps) {
      return fmtBytes(bps) + '/s';
    }

    function esc(s) {
      const d = document.createElement('div');
      d.textContent = s == null ? '' : String(s);
      return d.innerHTML;
    }

    function showMsg(text, isErr) {
      const el = document.getElementById('global-msg');
      el.textContent = text;
      el.className = 'alert-msg ' + (isErr ? 'alert-err' : 'alert-ok');
      setTimeout(() => { el.className = 'alert-msg'; }, 5000);
    }

    function setAuthMode(m) {
      authMode = m;
      document.getElementById('tab-admin-login').classList.toggle('active', m === 'admin');
      document.getElementById('tab-node-login').classList.toggle('active', m === 'node');
      document.getElementById('admin-login-fields').classList.toggle('hidden', m !== 'admin');
      document.getElementById('node-login-fields').classList.toggle('hidden', m !== 'node');
    }

    const byId = id => document.getElementById(id);
    function preview(value, id) {
      const out = byId(id);
      out.className = 'preview';
      out.textContent = '';
      if (!value.trim()) return;
      const reserved = new Set(Object.keys(appData.gateway.reserved_ports).map(Number));
      const parts = value.toLowerCase().split(',').map(v => v.trim());
      const ranges = [];
      for (let part of parts) {
        if (['all','*'].includes(part)) part = '1-65535';
        const m = part.match(/^([0-9]+)(?:\s*-\s*([0-9]+|max))?$/);
        const lo = m && Math.max(1, Number(m[1]));
        const hi = m && (m[2] === 'max' ? 65535 : Number(m[2] || m[1]));
        if (!m || hi < lo || hi > 65535 || (lo === hi && reserved.has(lo))) {
          out.classList.add('invalid');
          out.textContent = 'Use unreserved ports from 1 to 65535, for example 8907-9987.';
          return;
        }
        ranges.push([lo,hi]);
      }
      let count = 0, end = 0;
      for (const [lo,hi] of ranges.sort((a,b) => a[0]-b[0])) {
        const start = Math.max(lo,end+1);
        if (start > hi) continue;
        count += hi-start+1;
        for (const p of reserved) if (start <= p && p <= hi) count--;
        end = hi;
      }
      out.textContent = count.toLocaleString() + (count === 1 ? ' usable port' : ' usable ports') +
        (count > 500 ? ' · Only listening ports are forwarded for large ranges.' : '');
    }
    let format = 'single';
    function portMode(next) {
      if (format === next) return;
      format = next;
      const range = format === 'range', list = format === 'list';
      const start = byId('rule-ports');
      document.querySelectorAll('.port-types button').forEach((btn,i) =>
        btn.setAttribute('aria-pressed', String(['single','range','list'][i] === format)));
      byId('public-label').textContent = list ? 'Ports and ranges' : range ? 'Start port' : 'Public port';
      start.type = list ? 'text' : 'number';
      start.placeholder = list ? '8907-9987, 25565' : '8907';
      byId('end-field').classList.toggle('hidden',!range);
      byId('rule-end').disabled = !range;
      byId('rule-lport').disabled = format !== 'single';
      byId('rule-lport').parentElement.classList.toggle('hidden',format !== 'single');
      byId('create-port').textContent = range ? 'Create range' : list ? 'Create ports' : 'Create port';
      updatePortPreview();
      start.focus();
    }
    function portSpec() {
      const start = byId('rule-ports');
      if (format === 'list') return start.value.trim();
      if (!start.value) return '';
      return format === 'range' ? start.valueAsNumber + '-' + byId('rule-end').valueAsNumber : String(start.valueAsNumber);
    }
    function updatePortPreview() {
      const end = byId('rule-end');
      end.min = String(byId('rule-ports').valueAsNumber || 1);
      preview(format === 'range' && !end.value ? '' : portSpec(),'port-input-warn');
    }
    function showAssignment() {
      const node = appData.nodes[byId('rule-node').value];
      byId('active-ports').textContent = node ? node.name + ' · Allowed ports ' + node.assigned_ports : 'Select a node';
    }
    function openSSH() {
      const node = appData.nodes[byId('rule-node').value];
      if (!node) return showMsg('Select a node first.',true);
      const existing = appData.rules.find(r => r.node_id === node.id && r.service === 'ssh');
      byId('ssh-dialog').dataset.node = node.id;
      byId('ssh-assignment').textContent = byId('active-ports').textContent;
      byId('ssh-public').value = existing ? existing.ports : '';
      byId('ssh-local').value = existing ? existing.local_port : 22;
      byId('ssh-error').textContent = '';
      byId('ssh-dialog').showModal();
    }
    async function saveSSH(event) {
      event.preventDefault();
      const dialog = byId('ssh-dialog');
      const body = {node_id:dialog.dataset.node, public:Number(byId('ssh-public').value), local:Number(byId('ssh-local').value)};
      try {
        await api('/api/ssh',{method:'POST',body:JSON.stringify(body)});
        dialog.close();
        showMsg('SSH mapping saved. After sync, test with ssh -p ' + body.public + ' USER@' + appData.gateway.public_ip,false);
        await refreshDashboard();
      } catch (err) {
        byId('ssh-error').className = 'preview invalid';
        byId('ssh-error').textContent = err.message;
      }
    }

    async function api(path, opts = {}) {
      const res = await fetch(path, {
        headers: { 'Content-Type': 'application/json' },
        credentials: 'same-origin',
        ...opts
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok) {
        if (res.status === 401) { showLogin(); }
        throw new Error(data.error || ('HTTP ' + res.status));
      }
      return data;
    }

    function showLogin() {
      appData = null;
      document.querySelectorAll('dialog[open]').forEach(dialog => dialog.close());
      switchTab('ports');
      if (pollTimer) { clearInterval(pollTimer); pollTimer = null; }
      document.getElementById('app-view').classList.add('hidden');
      document.getElementById('login-view').classList.remove('hidden');
    }

    async function doLogin(e) {
      e.preventDefault();
      const errEl = document.getElementById('login-err');
      errEl.className = 'alert-msg';
      try {
        const body = authMode === 'admin'
          ? { mode: 'admin', username: document.getElementById('login-user').value, password: document.getElementById('login-pass').value }
          : { mode: 'node', token: document.getElementById('login-token').value };
        await api('/api/login', { method: 'POST', body: JSON.stringify(body) });
        document.getElementById('login-view').classList.add('hidden');
        document.getElementById('app-view').classList.remove('hidden');
        await refreshDashboard();
        if (!pollTimer) pollTimer = setInterval(refreshDashboard, 2000);
      } catch (err) {
        errEl.textContent = err.message;
        errEl.className = 'alert-msg alert-err';
      }
    }

    async function doLogout() {
      await api('/api/logout', { method: 'POST' }).catch(() => {});
      showLogin();
    }

    function switchTab(tab) {
      ['ports', 'checker', 'nodes', 'settings'].forEach(t => {
        document.getElementById('nav-' + t).classList.toggle('active', t === tab);
        document.getElementById('panel-' + t).classList.toggle('hidden', t !== tab);
      });
    }

    async function refreshDashboard() {
      try {
        const d = await api('/api/overview');
        appData = d;
        renderAll(d);
      } catch (err) {
        if (appData) {
          byId('engine-badge').textContent = 'Sync unavailable · Retrying';
          byId('engine-badge').className = 'badge badge-red';
        }
      }
    }

    function renderAll(d) {
      const gw = d.gateway;
      const tr = d.traffic;
      const isAdmin = d.role === 'admin';

      document.getElementById('nav-nodes').classList.toggle('hidden', !isAdmin);
      document.getElementById('nav-settings').classList.toggle('hidden', !isAdmin);
      document.getElementById('rule-node-wrap').classList.toggle('hidden', !isAdmin);
      document.getElementById('checker-node-wrap').classList.toggle('hidden', !isAdmin);

      document.getElementById('ip-badge').textContent = gw.public_ip + ' (:20000)';
      const mBadge = document.getElementById('mode-badge');
      mBadge.textContent = gw.mode === 'shared' ? 'Shared IPv4 Mode' : 'Dedicated IPv4 Mode';
      const eBadge = document.getElementById('engine-badge');
      eBadge.className = 'badge ' + (tr.frps_online ? 'badge-green' : 'badge-red');
      eBadge.innerHTML = '<span class="dot"></span>' + (tr.frps_online ? 'Tunnel Engine Online' : 'Tunnel Starting');

      const spLink = document.getElementById('success-page-link');
      spLink.href = 'http://' + gw.public_ip + ':' + (gw.success_port || 8080);

      document.getElementById('stat-in-speed').textContent = fmtSpeed(tr.in_bps);
      document.getElementById('stat-out-speed').textContent = fmtSpeed(tr.out_bps);
      document.getElementById('stat-in-total').textContent = fmtBytes(tr.total_in);
      document.getElementById('stat-out-total').textContent = fmtBytes(tr.total_out);
      document.getElementById('stat-conns').textContent = tr.active_conns;
      document.getElementById('stat-proxies').textContent = tr.online_proxies;

      const nodesArr = Object.values(d.nodes || {});
      const now = Date.now() / 1000;
      const onlineNodes = nodesArr.filter(n => (now - (n.last_seen || 0)) < 25).length;
      document.getElementById('stat-nodes-sub').textContent = 'Nodes Online: ' + onlineNodes + ' / ' + nodesArr.length;

      // Populate node dropdowns safely without resetting selection
      ['rule-node', 'checker-node'].forEach(selId => {
        const sel = document.getElementById(selId);
        if (!sel) return;
        const prevVal = sel.value;
        const signature = JSON.stringify(nodesArr.map(n => [n.id,n.name,n.assigned_ports]));
        if (sel.dataset.signature !== signature) {
          sel.replaceChildren(...nodesArr.map(n => new Option(n.name + ' (' + n.assigned_ports + ')', n.id)));
          if (d.nodes[prevVal]) sel.value = prevVal;
          sel.dataset.signature = signature;
        }
      });
      showAssignment();
      byId('new-node-form').classList.toggle('hidden',gw.mode !== 'shared');
      renderTestPagesTable(d);
      byId('assigned-summary').textContent = 'Rules follow current node assignments.';

      // Render Bandwidth Chart
      const hist = tr.history || [];
      if (hist.length > 1) {
        const maxVal = Math.max(1024, ...hist.map(h => Math.max(h.in_bps, h.out_bps)));
        const ptsIn = hist.map((h, idx) => {
          const x = (idx / Math.max(1, hist.length - 1)) * 800;
          const y = 115 - (h.in_bps / maxVal) * 105;
          return `${x.toFixed(1)},${y.toFixed(1)}`;
        });
        const ptsOut = hist.map((h, idx) => {
          const x = (idx / Math.max(1, hist.length - 1)) * 800;
          const y = 115 - (h.out_bps / maxVal) * 105;
          return `${x.toFixed(1)},${y.toFixed(1)}`;
        });
        document.getElementById('poly-in').setAttribute('points', `0,120 ${ptsIn.join(' ')} 800,120`);
        document.getElementById('poly-out').setAttribute('points', `0,120 ${ptsOut.join(' ')} 800,120`);
      }

      // Render Rules Table
      const rTbody = document.getElementById('rules-tbody');
      const rules = d.rules || [];
      if (!rules.length) {
        rTbody.innerHTML = '<tr><td colspan="7" style="text-align:center;color:var(--muted);">No port rules configured yet. Add a port or forward all assigned ports above.</td></tr>';
      } else {
        rTbody.innerHTML = rules.map(r => {
          const nName = (d.nodes[r.node_id] && d.nodes[r.node_id].name) || r.node_id;
          const pDisp = r.ports === '0-65535' ? '0-65535 (0–Max All Ports)' : r.ports;
          const lDisp = r.local_ip + ':' + (r.mode !== 'single' ? 'same' : (r.local_port || r.ports));
          return `<tr>
            <td><strong>${esc(r.name)}</strong></td>
            <td>${esc(nName)}</td>
            <td><span class="badge badge-purple">${esc(r.proto.toUpperCase())}</span></td>
            <td class="mono">${esc(pDisp)}</td>
            <td class="mono" style="color:var(--muted);">${esc(lDisp)}</td>
            <td><span class="badge ${r.enabled ? 'badge-green' : 'badge-red'}">${r.enabled ? 'Enabled' : 'Paused'}</span></td>
            <td style="display:flex;gap:6px;">
              <button class="btn btn-outline btn-sm" onclick="toggleRule('${esc(r.id)}')">${r.enabled ? 'Pause' : 'Enable'}</button>
              <button class="btn btn-crimson btn-sm" onclick="deleteRule('${esc(r.id)}')">Delete</button>
            </td>
          </tr>`;
        }).join('');
      }

      renderTrafficTable();

      if (isAdmin) {
        document.getElementById('btn-mode-dedicated').className = 'btn btn-sm ' + (gw.mode === 'dedicated' ? 'btn-green' : 'btn-outline');
        document.getElementById('btn-mode-shared').className = 'btn btn-sm ' + (gw.mode === 'shared' ? 'btn-green' : 'btn-outline');
        const setUser = document.getElementById('set-user');
        if (!setUser.value) setUser.value = gw.admin_user || 'admin';
        renderNodesTable(d, now);
      }
    }

    function renderTrafficTable() {
      if (!appData) return;
      const filter = (document.getElementById('traffic-filter').value || '').toLowerCase().trim();
      const items = (appData.proxies || []).filter(p => {
        if (!filter) return true;
        return String(p.port).includes(filter) || p.proto.includes(filter) || p.node_id.toLowerCase().includes(filter) || p.name.toLowerCase().includes(filter);
      });
      const tbody = document.getElementById('traffic-tbody');
      if (!items.length) {
        tbody.innerHTML = '<tr><td colspan="9" style="text-align:center;color:var(--muted);">No active port tunnels yet. Connect your Node server to watch live per-port TCP/UDP traffic.</td></tr>';
        return;
      }
      tbody.innerHTML = items.map(p => {
        const nName = (appData.nodes[p.node_id] && appData.nodes[p.node_id].name) || p.node_id;
        const on = p.status === 'online';
        return `<tr>
          <td class="mono"><strong>:${esc(p.port)}</strong></td>
          <td><span class="badge ${p.proto === 'tcp' ? 'badge-cyan' : 'badge-purple'}">${esc(p.proto.toUpperCase())}</span></td>
          <td>${esc(nName)}</td>
          <td><span class="badge ${on ? 'badge-green' : 'badge-red'}">${esc(p.status)}</span></td>
          <td class="mono">${esc(p.conns)}</td>
          <td class="mono" style="color:#38bdf8;">${fmtSpeed(p.in_bps)}</td>
          <td class="mono" style="color:#c084fc;">${fmtSpeed(p.out_bps)}</td>
          <td class="mono">${fmtBytes(p.traffic_in)}</td>
          <td class="mono">${fmtBytes(p.traffic_out)}</td>
        </tr>`;
      }).join('');
    }

    function renderNodesTable(d, now) {
      const tbody = document.getElementById('nodes-tbody');
      const gw = d.gateway;
      const nodesArr = Object.values(d.nodes || {});
      tbody.innerHTML = nodesArr.map(n => {
        const online = (now - (n.last_seen || 0)) < 25;
        const nt = (d.node_traffic && d.node_traffic[n.id]) || { traffic_in: 0, traffic_out: 0, in_bps: 0, out_bps: 0 };
        const cmd = `curl -sSL ${gw.install_url} | sudo bash -s -- node --server ${gw.public_ip} --token ${n.token}`;
        return `<tr>
          <td><strong>${esc(n.name)}</strong><div class="mono" style="font-size:0.75rem;color:var(--muted);">ID: ${esc(n.id)}</div></td>
          <td>
            <span class="badge ${online ? 'badge-green' : 'badge-red'}">${online ? 'Connected' : 'Waiting'}</span>
            <div style="font-size:0.78rem;color:var(--muted);margin-top:4px;">${esc(n.hostname || n.client_ip || 'No heartbeat yet')}</div>
          </td>
          <td class="mono">
            <span>${esc(n.assigned_ports)}</span>
            <div style="margin-top:6px;">
              <button class="btn btn-outline btn-sm" onclick="promptAssignPorts('${esc(n.id)}', '${esc(n.assigned_ports)}')">Assign Ports</button>
            </div>
          </td>
          <td>
            <button class="btn btn-outline btn-sm" onclick="toggleNodeAuto('${esc(n.id)}', ${!n.auto_forward})">${n.auto_forward ? 'ON (Auto)' : 'OFF (Manual)'}</button>
          </td>
          <td class="mono" style="font-size:0.8rem;">
            ↓ ${fmtBytes(nt.traffic_in)} (${fmtSpeed(nt.in_bps)})<br>
            ↑ ${fmtBytes(nt.traffic_out)} (${fmtSpeed(nt.out_bps)})
          </td>
          <td style="min-width:290px;">
            <div class="cmd-snippet">${esc(cmd)}</div>
            <div style="display:flex;gap:6px;margin-top:8px;">
              <button class="btn btn-outline btn-sm" onclick="navigator.clipboard.writeText('${esc(cmd)}');showMsg('Copied 1-command Node installer!', false)">Copy Command</button>
              ${n.id !== 'primary' ? `<button class="btn btn-crimson btn-sm" onclick="deleteNode('${esc(n.id)}')">Revoke</button>` : ''}
            </div>
          </td>
        </tr>`;
      }).join('');
    }

    async function addRule(e) {
      e.preventDefault();
      try {
        const body = {
          node_id: document.getElementById('rule-node').value,
          name: document.getElementById('rule-name').value || 'Custom Port',
          proto: document.getElementById('rule-proto').value,
          ports: portSpec(),
          local_ip: document.getElementById('rule-lip').value || '127.0.0.1',
          local_port: format === 'single' ? byId('rule-lport').value || null : null
        };
        byId('create-port').disabled = true;
        const res = await api('/api/rules', { method: 'POST', body: JSON.stringify(body) });
        byId('rule-ports').value = '';
        byId('rule-end').value = '';
        byId('rule-end').min = '1';
        document.getElementById('rule-lport').value = '';
        document.getElementById('port-input-warn').className = 'alert-msg';
        showMsg(res.message || 'Port forwarding rule added!', false);
        await refreshDashboard();
      } catch (err) {
        showMsg(err.message, true);
      } finally {
        byId('create-port').disabled = false;
      }
    }

    async function quickZeroMax(proto) {
      try {
        const nodeId = document.getElementById('rule-node').value || (appData && Object.keys(appData.nodes)[0]);
        const node = appData && appData.nodes[nodeId];
        const portsSpec = node.assigned_ports;
        if (!confirm('Forward ' + portsSpec + ' on ' + node.name + ' (' + proto.toUpperCase() + ')?')) return;
        const res = await api('/api/rules', {
          method: 'POST',
          body: JSON.stringify({
            node_id: nodeId,
            name: portsSpec === '0-65535' ? `0-Max All Ports (${proto.toUpperCase()})` : `All Assigned Ports (${proto.toUpperCase()})`,
            proto,
            ports: portsSpec,
            local_ip: '127.0.0.1'
          })
        });
        showMsg(res.message || '0–Max port forwarding activated! (Ports 2244, 7500 & 20000 protected)', false);
        await refreshDashboard();
      } catch (err) {
        showMsg(err.message, true);
      }
    }

    async function toggleRule(id) {
      try {
        await api('/api/rules/toggle', { method: 'POST', body: JSON.stringify({ id }) });
        await refreshDashboard();
      } catch (err) { showMsg(err.message, true); }
    }

    async function deleteRule(id) {
      try {
        await api('/api/rules/delete', { method: 'POST', body: JSON.stringify({ id }) });
        await refreshDashboard();
      } catch (err) { showMsg(err.message, true); }
    }

    async function setGatewayMode(mode) {
      try {
        await api('/api/gateway/mode', { method: 'POST', body: JSON.stringify({ mode }) });
        showMsg('Gateway switched to ' + (mode === 'shared' ? 'Shared IPv4' : 'Dedicated IPv4') + ' mode!', false);
        await refreshDashboard();
      } catch (err) { showMsg(err.message, true); }
    }

    async function createNode(e) {
      e.preventDefault();
      try {
        const body = {
          name: document.getElementById('new-node-name').value || 'Shared-Node',
          assigned_ports: document.getElementById('new-node-ports').value,
          auto_forward: document.getElementById('new-node-auto').value === 'true'
        };
        await api('/api/nodes', { method: 'POST', body: JSON.stringify(body) });
        document.getElementById('new-node-name').value = '';
        document.getElementById('new-node-ports').value = '';
        byId('new-preview').textContent = '';
        showMsg('Node created & ports assigned! Copy its 1-line install command below.', false);
        await refreshDashboard();
      } catch (err) { showMsg(err.message, true); }
    }

    function promptAssignPorts(nodeId, currentPorts) {
      const dialog = byId('allocation');
      dialog.dataset.node = nodeId;
      byId('allocation-title').textContent = 'Assign ports · ' + appData.nodes[nodeId].name;
      byId('allocation-spec').value = currentPorts;
      preview(currentPorts,'allocation-preview');
      dialog.showModal();
      byId('allocation-spec').select();
    }
    async function saveAssignment(event) {
      event.preventDefault();
      const dialog = byId('allocation');
      const body = {node_id:dialog.dataset.node, assigned_ports:byId('allocation-spec').value};
      try {
        const result = await api('/api/nodes/assign',{method:'POST',body:JSON.stringify(body)});
        dialog.close();
        showMsg('Assigned ' + result.assigned_ports + ' to ' + body.node_id,false);
        await refreshDashboard();
      } catch (err) {
        byId('allocation-preview').className = 'preview invalid';
        byId('allocation-preview').textContent = err.message;
      }
    }

    async function toggleNodeAuto(nodeId, autoVal) {
      try {
        await api('/api/nodes/auto', { method: 'POST', body: JSON.stringify({ node_id: nodeId, auto_forward: autoVal }) });
        await refreshDashboard();
      } catch (err) { showMsg(err.message, true); }
    }

    async function deleteNode(nodeId) {
      if (!confirm('Revoke node ' + nodeId + ' and remove all its forwarded ports?')) return;
      try {
        await api('/api/nodes/delete', { method: 'POST', body: JSON.stringify({ node_id: nodeId }) });
        showMsg('Node revoked.', false);
        await refreshDashboard();
      } catch (err) { showMsg(err.message, true); }
    }

    function renderTestPagesTable(d) {
      const tbody = document.getElementById('testpages-tbody');
      if (!tbody) return;
      const gwIp = d.gateway.public_ip;
      const rows = [];
      Object.values(d.nodes || {}).forEach(n => {
        (n.test_pages || []).forEach(p => {
          rows.push({ port: p, node_id: n.id, node_name: n.name });
        });
      });
      if (!rows.length) {
        tbody.innerHTML = '<tr><td colspan="5" style="text-align:center;color:var(--muted);">No temporary Test Pages active (Success Page on :8080 runs separately). Add any port above to test in your browser!</td></tr>';
        return;
      }
      tbody.innerHTML = rows.map(r => {
        const url = `http://${gwIp}:${r.port}`;
        return `<tr>
          <td class="mono"><strong>:${esc(r.port)}</strong></td>
          <td>${esc(r.node_name)}</td>
          <td class="mono"><a href="${esc(url)}" target="_blank" style="color:#38bdf8;text-decoration:none;">${esc(url)} ↗</a></td>
          <td><span class="badge badge-cyan">HTTP Page + UDP Echo</span></td>
          <td style="display:flex;gap:6px;">
            <a href="${esc(url)}" target="_blank" class="btn btn-outline btn-sm">Open Page ↗</a>
            <button class="btn btn-crimson btn-sm" onclick="removeTestPage(${Number(r.port)}, '${esc(r.node_id)}')">Stop</button>
          </td>
        </tr>`;
      }).join('');
    }

    async function runPortCheck(portsSpec) {
      const btn = document.getElementById('btn-run-check');
      const tbody = document.getElementById('checker-tbody');
      if (btn) btn.textContent = 'Checking...';
      tbody.innerHTML = '<tr><td colspan="6" style="text-align:center;color:#38bdf8;">Probing Gateway &amp; Node ports end-to-end...</td></tr>';
      try {
        const nodeId = document.getElementById('checker-node').value || (appData && Object.keys(appData.nodes)[0]);
        const res = await api('/api/ports/check', {
          method: 'POST',
          body: JSON.stringify({ node_id: nodeId, ports: portsSpec || '' })
        });
        const items = res.results || [];
        const gwIp = (appData && appData.gateway.public_ip) || location.hostname;
        if (!items.length) {
          tbody.innerHTML = '<tr><td colspan="6" style="text-align:center;color:var(--muted);">No forwarded ports found to test. Add a port rule or type custom ports above!</td></tr>';
        } else {
          tbody.innerHTML = items.map(it => {
            let stBadge = '<span class="badge badge-red">🔴 Not Bound</span>';
            if (it.state === 'open') {
              stBadge = `<span class="badge badge-green">✅ Verified (${esc(it.latency_ms)} ms)</span>`;
            } else if (it.state === 'tunnel_only') {
              stBadge = `<span class="badge badge-purple" style="color:#fde68a;border-color:rgba(245,158,11,0.5);">🟡 Tunnel Open — No App on Node :${esc(it.local_port)}</span>`;
            }
            const gwBadge = it.gateway_bound ? '<span class="badge badge-green">BOUND</span>' : '<span class="badge badge-red">OFFLINE</span>';
            const nlBadge = it.test_page_active
              ? '<span class="badge badge-cyan">TEST PAGE ACTIVE</span>'
              : (it.node_listening ? '<span class="badge badge-green">APP LISTENING</span>' : '<span class="badge badge-red">IDLE</span>');
            const url = `http://${gwIp}:${it.port}`;
            return `<tr>
              <td class="mono"><strong>:${esc(it.port)}</strong> <span style="font-size:0.75rem;color:var(--muted);">(${esc(it.proto.toUpperCase())})</span></td>
              <td>${esc(it.node_name)}</td>
              <td>${gwBadge}</td>
              <td>${nlBadge}</td>
              <td>${stBadge}<div style="font-size:0.76rem;color:var(--muted);margin-top:3px;">${esc(it.detail || '')}</div></td>
              <td style="display:flex;gap:6px;flex-wrap:wrap;">
                <a href="${esc(url)}" target="_blank" class="btn btn-outline btn-sm">Open :${esc(it.port)} ↗</a>
                ${!it.node_listening && !it.test_page_active ? `<button class="btn btn-green btn-sm" onclick="quickSpawnTestPage(${Number(it.port)}, '${esc(it.node_id)}')">Launch Test Page</button>` : ''}
              </td>
            </tr>`;
          }).join('');
        }
      } catch (err) {
        tbody.innerHTML = `<tr><td colspan="6" style="text-align:center;color:#fda4af;">${esc(err.message)}</td></tr>`;
      } finally {
        if (btn) btn.textContent = 'Run Live Port Probe';
      }
    }

    async function addTestPages(e) {
      e.preventDefault();
      try {
        const nodeId = document.getElementById('checker-node').value || (appData && Object.keys(appData.nodes)[0]);
        const spec = document.getElementById('tp-ports-input').value;
        const res = await api('/api/test-pages/add', {
          method: 'POST',
          body: JSON.stringify({ node_id: nodeId, ports: spec })
        });
        document.getElementById('tp-ports-input').value = '';
        showMsg(res.message || 'Live Test Page(s) launched! Syncs to Node in ~2 seconds.', false);
        await refreshDashboard();
      } catch (err) { showMsg(err.message, true); }
    }

    async function quickSpawnTestPage(port, nodeId) {
      try {
        const res = await api('/api/test-pages/add', {
          method: 'POST',
          body: JSON.stringify({ node_id: nodeId, ports: String(port) })
        });
        showMsg(res.message || ('Launching Test Page on port ' + port + '... wait 2s then click Open!'), false);
        await refreshDashboard();
        setTimeout(() => runPortCheck(String(port)), 3000);
      } catch (err) { showMsg(err.message, true); }
    }

    async function removeTestPage(portOrAll, nodeId) {
      try {
        const nid = nodeId || document.getElementById('checker-node').value || (appData && Object.keys(appData.nodes)[0]);
        await api('/api/test-pages/remove', {
          method: 'POST',
          body: JSON.stringify({ node_id: nid, port: portOrAll })
        });
        showMsg('Stopped Test Page(s) and freed local port(s).', false);
        await refreshDashboard();
      } catch (err) { showMsg(err.message, true); }
    }

    async function updateCredentials(e) {
      e.preventDefault();
      try {
        await api('/api/gateway/credentials', {
          method: 'POST',
          body: JSON.stringify({
            username: document.getElementById('set-user').value,
            password: document.getElementById('set-pass').value
          })
        });
        document.getElementById('set-pass').value = '';
        showMsg('Dashboard credentials updated!', false);
      } catch (err) { showMsg(err.message, true); }
    }

    // Initial check
    (async () => {
      try {
        await refreshDashboard();
        if (appData) {
          document.getElementById('app-view').classList.remove('hidden');
          pollTimer = setInterval(refreshDashboard, 2000);
        } else {
          showLogin();
        }
      } catch {
        showLogin();
      }
    })();
  </script>
</body>
</html>
"""


# ==============================================================================
# CORE BUSINESS LOGIC OPERATIONS (SHARED BY WEB API & ADMIN CLI)
# ==============================================================================
def validate_assignment(node, ranges):
    allowed, _, _ = parse_port_ranges(node.get("assigned_ports", ""), False)
    for start, end in ranges:
        if not 1 <= start <= end <= 65535:
            raise ValueError("Public ports must be between 1 and 65535.")
        cursor = start
        for low, high in allowed:
            if high < cursor:
                continue
            while cursor <= end and cursor in RESERVED_PORTS:
                cursor += 1
            if cursor < low or cursor > end:
                break
            cursor = high + 1
        while cursor <= end and cursor in RESERVED_PORTS:
            cursor += 1
        if cursor <= end:
            raise ValueError(f"Port {cursor} is outside {node['name']}'s assignment ({node['assigned_ports']}).")


def set_mode(state, mode):
    if mode not in ("shared", "dedicated"):
        raise ValueError("Choose shared or dedicated.")
    if mode == "dedicated" and len(state["nodes"]) > 1:
        raise ValueError("Dedicated mode requires a single node. Remove extra nodes first.")
    # Keep existing limits across mode switches, including custom dedicated ranges.
    state["gateway"]["mode"] = mode


def op_ssh(state, nid, public, local):
    if nid not in state["nodes"]:
        raise ValueError("Unknown node.")
    for port in (public, local):
        if type(port) is not int or not 1 <= port <= 65535 or port in RESERVED_PORTS:
            raise ValueError("Choose an unreserved SSH port from 1 to 65535.")
    node = state["nodes"][nid]
    validate_assignment(node, [(public, public)])
    if public in node.get("test_pages", []):
        raise ValueError("Stop the test page on this port first.")
    for rule in state["rules"]:
        if rule["node_id"] != nid or rule.get("service") == "ssh" or not rule.get("enabled", True):
            continue
        if rule["proto"] != "udp" and rule["ports"] == str(public):
            raise ValueError("An explicit TCP rule already uses this port. Choose another port or remove it.")
    existing = next((p for p in build_desired_proxies_for_node(state, node)
                     if p["type"] == "tcp" and p["remotePort"] == public), None)
    with TRAFFIC_LOCK:
        online = PROXY_TRAFFIC.get(f"{nid}:{public}:tcp", {}).get("status") == "online"
    if existing is None or not online:
        with socket.socket() as probe:
            try:
                probe.bind(("0.0.0.0", public))
            except OSError as err:
                raise ValueError(f"Gateway TCP port {public} is unavailable.") from err
    if public != local and any(p["proto"] == "tcp" and p["port"] == public for p in node.get("listening_ports", [])):
        raise ValueError("Another node service listens on that port. Choose another public port.")
    state["rules"] = [r for r in state["rules"] if not (r["node_id"] == nid and r.get("service") == "ssh")]
    rule, _ = op_add_rule(state, nid, "SSH", "tcp", str(public), local_port=local)
    rule["service"] = "ssh"
    # A single SSH mapping takes precedence over catch-all and range rules.
    state["rules"].insert(0, state["rules"].pop())
    return rule


def op_add_rule(state, node_id, name, proto, ports_spec, local_ip="127.0.0.1", local_port=None):
    if node_id not in state["nodes"]:
        raise ValueError(f"Node '{node_id}' does not exist.")
    proto = (proto or "both").lower()
    if proto not in ("tcp", "udp", "both"):
        raise ValueError("Protocol must be 'tcp', 'udp', or 'both'.")

    ranges, skipped, is_all = parse_port_ranges(ports_spec, reject_explicit_reserved=True)

    node = state["nodes"][node_id]
    validate_assignment(node, ranges)

    norm_ports = "0-65535" if is_all else ",".join(f"{s}-{e}" if s != e else f"{s}" for s, e in ranges)
    mode = "all" if is_all else ("single" if len(ranges) == 1 and ranges[0][0] == ranges[0][1] else "range")
    if mode != "single" and local_port:
        raise ValueError("Only single ports can map to a different local port.")
    lport_int = None
    if mode == "single":
        lport_int = int(local_port) if local_port else ranges[0][0]
        if lport_int < 1 or lport_int > 65535:
            raise ValueError("Local port must be between 1 and 65535.")

    if mode == "single" and proto != "udp" and any(
        r["node_id"] == node_id and r.get("service") == "ssh" and r["ports"] == norm_ports
        for r in state["rules"]
    ):
        raise ValueError("This TCP port has an SSH mapping. Edit it using Set up SSH.")
    rule = {
        "id": "rule-" + secrets.token_hex(5),
        "node_id": node_id,
        "name": (name or f"Port {norm_ports}").strip()[:60],
        "proto": proto,
        "mode": mode,
        "ports": norm_ports,
        "local_ip": (local_ip or "127.0.0.1").strip(),
        "local_port": lport_int,
        "enabled": True,
        "created_at": time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime()),
    }
    fields = ("node_id", "proto", "ports", "local_ip", "local_port")
    for previous in state["rules"]:
        if previous.get("enabled", True) and all(previous.get(k) == rule[k] for k in fields):
            raise ValueError("This forwarding rule is already active.")
    state["rules"].append(rule)
    msg = f"Forwarded {norm_ports} ({proto.upper()}) on {node['name']}."
    if count_ports_in_ranges(ranges) > MAX_DIRECT_EXPAND:
        msg += " Large ranges forward listening ports as services start."
    if skipped:
        msg += f" (Protected reserved ports {', '.join(map(str, skipped))} automatically skipped.)"
    return rule, msg


def checked_assignment(state, node_id, spec):
    ranges, _, is_all = parse_port_ranges(spec)
    for other_id, other in state["nodes"].items():
        if other_id == node_id:
            continue
        other_ranges, _, _ = parse_port_ranges(other["assigned_ports"], False)
        overlap = ranges_overlap(ranges, other_ranges)
        if overlap:
            raise ValueError(f"Port {overlap[0]} belongs to {other['name']} ({other_id}). Narrow that assignment first.")
    return "0-65535" if is_all else ",".join(f"{lo}-{hi}" if lo != hi else str(lo) for lo, hi in ranges)


def op_create_node(state, name, assigned_ports, auto_forward=True):
    clean_name = (name or "Node").strip()[:48]
    slug = re.sub(r"[^a-z0-9]+", "-", clean_name.lower()).strip("-") or "node"
    node_id = f"{slug}-{secrets.token_hex(2)}"

    if state["gateway"]["mode"] == "dedicated" and state["nodes"]:
        raise ValueError("Switch to Shared IPv4 and limit the primary assignment before adding nodes.")

    norm_spec = checked_assignment(state, node_id, assigned_ports)
    node = {
        "id": node_id,
        "name": clean_name,
        "token": secrets.token_hex(16),
        "assigned_ports": norm_spec,
        "auto_forward": bool(auto_forward),
        "last_seen": 0,
        "client_ip": "",
        "hostname": "",
        "listening_ports": [],
        "test_pages": [],
        "created_at": time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime()),
    }
    state["nodes"][node_id] = node
    return node


def op_assign_node_ports(state, node_id, assigned_ports):
    if node_id not in state["nodes"]:
        raise ValueError(f"Node '{node_id}' not found.")
    norm_spec = checked_assignment(state, node_id, assigned_ports)
    node = state["nodes"][node_id]
    node["assigned_ports"] = norm_spec
    allowed, _, _ = parse_port_ranges(norm_spec)
    node["test_pages"] = [p for p in node.get("test_pages", []) if port_in_ranges(int(p), allowed)]
    return norm_spec


def op_add_test_pages(state, node_id, ports_spec):
    if node_id not in state["nodes"]:
        raise ValueError(f"Node '{node_id}' not found.")
    node = state["nodes"][node_id]
    ranges, _, is_all = parse_port_ranges(ports_spec, reject_explicit_reserved=True)
    if is_all or count_ports_in_ranges(ranges) > 25:
        raise ValueError("Please specify up to 25 ports at a time for live Test Pages (e.g. 3000, 5000, 30000-30010).")

    validate_assignment(node, ranges)
    cur = set(int(x) for x in (node.get("test_pages") or []) if str(x).isdigit())
    added = []
    for s, e in ranges:
        for p in range(s, e + 1):
            if p not in INTERNAL_SKIP_PORTS:
                cur.add(p)
                added.append(p)
    if len(cur) > 50:
        raise ValueError("Maximum 50 concurrent Test Pages per Node. Stop unused Test Pages first.")
    node["test_pages"] = sorted(cur)
    return added


def op_remove_test_pages(state, node_id, port_or_all):
    if node_id not in state["nodes"]:
        raise ValueError(f"Node '{node_id}' not found.")
    node = state["nodes"][node_id]
    if str(port_or_all).lower() == "all":
        node["test_pages"] = []
    else:
        p = int(port_or_all)
        node["test_pages"] = [x for x in (node.get("test_pages") or []) if int(x) != p]


def probe_single_port(port, proto, gw_bound, node_listening, tp_active, node_id, node_name, local_port):
    t0 = time.perf_counter()
    state_str = "closed"
    detail = "Port is not bound on Gateway yet."
    latency_ms = 0

    # Try TCP probe first if tcp or both
    if proto in ("tcp", "both"):
        try:
            with socket.create_connection(("127.0.0.1", int(port)), timeout=0.6) as s:
                t_conn = (time.perf_counter() - t0) * 1000.0
                gw_bound = True
                s.settimeout(0.22)
                if tp_active:
                    try:
                        s.sendall(b"GET / HTTP/1.0\r\nHost: vampire-check\r\n\r\n")
                    except Exception:
                        pass
                try:
                    chunk = s.recv(64)
                    if chunk == b"":
                        # Immediate EOF -> frps accepted, frpc couldn't connect to localPort on Node
                        state_str = "tunnel_only"
                        latency_ms = round(t_conn, 1)
                        detail = f"Gateway :{port} accepted TCP, but nothing answered on Node 127.0.0.1:{local_port}."
                    else:
                        state_str = "open"
                        latency_ms = round((time.perf_counter() - t0) * 1000.0, 1)
                        detail = "End-to-end TCP connection verified (Node service responded)."
                except socket.timeout:
                    # Socket stayed open waiting for client data -> service on Node accepted connection!
                    state_str = "open"
                    latency_ms = round(t_conn, 1)
                    detail = "End-to-end TCP tunnel open & holding connection."
        except Exception:
            if gw_bound:
                state_str = "tunnel_only"
                detail = "Proxy registered in tunnel; awaiting local service."

    # Also verify UDP round-trip if UDP Echo Test Page is active or proto == udp
    if tp_active or proto == "udp":
        try:
            usock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            usock.settimeout(0.45)
            u0 = time.perf_counter()
            usock.sendto(b"VAMPIRE_PING", ("127.0.0.1", int(port)))
            data, _ = usock.recvfrom(64)
            usock.close()
            if b"VAMPIRE_PONG" in data:
                state_str = "open"
                gw_bound = True
                latency_ms = round((time.perf_counter() - u0) * 1000.0, 1)
                detail = "End-to-end HTTP + UDP Echo round-trip verified!"
        except Exception:
            if proto == "udp" and gw_bound and state_str == "closed":
                state_str = "open" if node_listening else "tunnel_only"
                detail = "UDP tunnel bound on Gateway" + (" & Node listening." if node_listening else " (stateless UDP; launch Test Page to echo-verify).")

    return {
        "port": int(port),
        "local_port": int(local_port),
        "proto": proto,
        "node_id": node_id,
        "node_name": node_name,
        "gateway_bound": bool(gw_bound),
        "node_listening": bool(node_listening),
        "test_page_active": bool(tp_active),
        "state": state_str,
        "latency_ms": latency_ms,
        "detail": detail,
    }


def check_ports_live(state, node_id, ports_spec=""):
    if node_id not in state["nodes"]:
        raise ValueError(f"Node '{node_id}' not found.")
    node = state["nodes"][node_id]
    nname = node.get("name", node_id)
    listening = node.get("listening_ports") or []
    listen_ports = {int(x["port"]) for x in listening if "port" in x}
    tp_set = {int(x) for x in (node.get("test_pages") or []) if str(x).isdigit()}

    with TRAFFIC_LOCK:
        px_snap = dict(PROXY_TRAFFIC)

    targets = {}
    selected = None
    if ports_spec and str(ports_spec).strip():
        ranges, _, is_all = parse_port_ranges(ports_spec)
        if is_all or count_ports_in_ranges(ranges) > 60:
            raise ValueError("Choose up to 60 ports, or leave blank to check the first 60 active ports.")
        validate_assignment(node, ranges)
        selected = {p for lo, hi in ranges for p in range(lo, hi + 1) if p not in INTERNAL_SKIP_PORTS}

    for px in build_desired_proxies_for_node(state, node):
        rp, pr = px["remotePort"], px["type"]
        if selected is not None and rp not in selected:
            continue
        lp = px["localPort"]
        if rp in targets:
            # The combined check probes TCP first. Keep its mapped SSH destination.
            targets[rp] = ("both", lp if pr == "tcp" else targets[rp][1])
        else:
            targets[rp] = (pr, lp)
    for p in selected or ():
        targets.setdefault(p, ("both", p))

    port_list = sorted(targets.keys())[:60]
    if not port_list:
        return []

    tasks = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=min(16, len(port_list))) as pool:
        for p in port_list:
            pr, lp = targets[p]
            gw_on = (
                px_snap.get(f"{node_id}:{p}:tcp", {}).get("status") == "online"
                or px_snap.get(f"{node_id}:{p}:udp", {}).get("status") == "online"
            )
            tasks.append(pool.submit(
                probe_single_port,
                p,
                pr,
                gw_on,
                (lp in listen_ports),
                (p in tp_set),
                node_id,
                nname,
                lp,
            ))
        return [f.result() for f in tasks]


# ==============================================================================
# HTTP SERVER & API HANDLER
# ==============================================================================
class ThreadedHTTPServer(socketserver.ThreadingMixIn, HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class DashboardHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return  # Keep systemd journal clean

    def _send_json(self, payload, status=200, set_cookie=None):
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        if set_cookie:
            self.send_header("Set-Cookie", set_cookie)
        self.end_headers()
        self.wfile.write(raw)

    def _send_html(self, html_str, status=200):
        raw = html_str.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("X-Frame-Options", "SAMEORIGIN")
        self.end_headers()
        self.wfile.write(raw)

    def _read_json(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0:
            return {}
        raw = self.rfile.read(min(length, 1024 * 512))
        return json.loads(raw.decode("utf-8"))

    def _get_session(self):
        # Allow local CLI internal key bypass from 127.0.0.1
        ikey = self.headers.get("X-Vampire-Internal")
        if ikey and self.client_address[0] in ("127.0.0.1", "::1"):
            if hmac.compare_digest(ikey, ensure_internal_key()):
                return {"role": "admin", "node_id": None}

        # Allow Node CLI authentication via X-Vampire-Token header
        ntok = self.headers.get("X-Vampire-Token")
        if ntok:
            st = load_state()
            node = find_node_by_token(st, ntok.strip())
            if node:
                return {"role": "node", "node_id": node["id"]}

        cookie_hdr = self.headers.get("Cookie")
        if not cookie_hdr:
            return None
        c = http.cookies.SimpleCookie()
        try:
            c.load(cookie_hdr)
        except Exception:
            return None
        if "vampire_sid" not in c:
            return None
        sid = c["vampire_sid"].value
        sess = SESSIONS.get(sid)
        if not sess or sess["exp"] < time.time():
            SESSIONS.pop(sid, None)
            return None
        return sess

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path

        if path == "/" or path == "/index.html":
            return self._send_html(DASHBOARD_HTML)

        if path == "/api/health":
            return self._send_json({"ok": True, "service": "vampire-dashboard", "port": 7500})

        if path == "/api/overview":
            sess = self._get_session()
            if not sess:
                return self._send_json({"error": "Authentication required"}, 401)
            state = load_state()
            gw = state["gateway"]
            role = sess["role"]
            scoped_node = sess.get("node_id")

            with TRAFFIC_LOCK:
                tr_copy = dict(GLOBAL_TRAFFIC)
                tr_copy["history"] = list(GLOBAL_TRAFFIC["history"])
                all_proxies = list(PROXY_TRAFFIC.values())
                nt_copy = dict(NODE_TRAFFIC)

            if role == "admin":
                nodes_out = state["nodes"]
                rules_out = state["rules"]
                proxies_out = sorted(all_proxies, key=lambda x: (x["port"], x["proto"]))
            else:
                n_obj = state["nodes"].get(scoped_node)
                nodes_out = {scoped_node: n_obj} if n_obj else {}
                rules_out = [r for r in state["rules"] if r.get("node_id") == scoped_node]
                proxies_out = sorted(
                    [p for p in all_proxies if p.get("node_id") == scoped_node],
                    key=lambda x: (x["port"], x["proto"]),
                )
                nt_single = nt_copy.get(scoped_node, {"traffic_in": 0, "traffic_out": 0, "in_bps": 0, "out_bps": 0, "conns": 0, "online_proxies": 0})
                tr_copy["total_in"] = nt_single["traffic_in"]
                tr_copy["total_out"] = nt_single["traffic_out"]
                tr_copy["in_bps"] = nt_single["in_bps"]
                tr_copy["out_bps"] = nt_single["out_bps"]
                tr_copy["active_conns"] = nt_single["conns"]
                tr_copy["online_proxies"] = nt_single["online_proxies"]

            return self._send_json({
                "role": role,
                "gateway": {
                    "public_ip": gw.get("public_ip"),
                    "mode": gw.get("mode", "dedicated"),
                    "bind_port": gw.get("bind_port", 20000),
                    "dashboard_port": gw.get("dashboard_port", 7500),
                    "success_port": gw.get("success_port", 8080),
                    "admin_user": gw.get("admin_user", "admin") if role == "admin" else None,
                    "install_url": gw.get("install_url", "https://iproute.vampirenodes.in"),
                    "reserved_ports": RESERVED_PORTS,
                },
                "nodes": nodes_out,
                "rules": rules_out,
                "proxies": proxies_out,
                "node_traffic": nt_copy if role == "admin" else {scoped_node: nt_copy.get(scoped_node, {})},
                "traffic": tr_copy,
            })

        return self._send_json({"error": "Not found"}, 404)

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)

        try:
            body = self._read_json()
        except Exception:
            return self._send_json({"error": "Invalid JSON body"}, 400)

        # ------------------------------------------------------------------
        # 1. FRP Server HTTP Plugin Hook (127.0.0.1 only)
        #    Enforces Node Token Login & Shared IPv4 Assigned Ports + 7500/20000 block!
        # ------------------------------------------------------------------
        if path == "/api/frp/plugin":
            if self.client_address[0] not in ("127.0.0.1", "::1"):
                return self._send_json({"reject": True, "reject_reason": "forbidden"}, 403)
            op = (qs.get("op") or [""])[0]
            content = body.get("content") or {}
            state = load_state()

            if op == "Login":
                metas = content.get("metas") or {}
                ntoken = metas.get("node_token") or ""
                node = find_node_by_token(state, ntoken)
                if not node:
                    return self._send_json({"reject": True, "reject_reason": "Invalid or revoked Vampire Node Token"})
                return self._send_json({"reject": False, "unchange": True})

            if op == "NewProxy":
                user_info = content.get("user") or {}
                metas = user_info.get("metas") or {}
                ntoken = metas.get("node_token") or ""
                node = find_node_by_token(state, ntoken)
                if not node:
                    return self._send_json({"reject": True, "reject_reason": "Unauthorized node"})

                rport = int(content.get("remote_port") or 0)
                if rport in RESERVED_PORTS:
                    return self._send_json({
                        "reject": True,
                        "reject_reason": f"Port {rport} is reserved ({RESERVED_PORTS[rport]})",
                    })
                try:
                    validate_assignment(node, [(rport, rport)])
                except ValueError as err:
                    return self._send_json({"reject": True, "reject_reason": str(err)})
                return self._send_json({"reject": False, "unchange": True})

            return self._send_json({"reject": False, "unchange": True})

        # ------------------------------------------------------------------
        # 2. Node Handshake & Live Sync Endpoint (Authenticated by Node Token)
        # ------------------------------------------------------------------
        if path == "/api/node/sync":
            token = body.get("token") or ""
            with STATE_LOCK:
                state = load_state()
                node = find_node_by_token(state, token)
                if not node:
                    return self._send_json({"error": "Invalid or revoked Node Token"}, 403)

                node["last_seen"] = time.time()
                node["client_ip"] = self.client_address[0]
                if body.get("hostname"):
                    node["hostname"] = str(body["hostname"])[:64]
                if isinstance(body.get("listening"), list):
                    clean_l = []
                    for item in body["listening"][:2000]:
                        if isinstance(item, dict) and "port" in item and "proto" in item:
                            try:
                                p_num = int(item["port"])
                                pr_s = str(item["proto"]).lower()
                                if 1 <= p_num <= 65535 and p_num not in INTERNAL_SKIP_PORTS and pr_s in ("tcp", "udp"):
                                    clean_l.append({"port": p_num, "proto": pr_s})
                            except Exception:
                                pass
                    node["listening_ports"] = clean_l
                save_state(state)
                desired = build_desired_proxies_for_node(state, node)
                gw = state["gateway"]
                return self._send_json({
                    "ok": True,
                    "node_id": node["id"],
                    "node_name": node["name"],
                    "gateway_mode": gw.get("mode", "dedicated"),
                    "assigned_ports": node.get("assigned_ports", ""),
                    "frp_server_port": gw.get("bind_port", 20000),
                    "frp_master_token": gw.get("frp_master_token"),
                    "success_port": gw.get("success_port", 8080),
                    "test_pages": node.get("test_pages", []),
                    "proxies": desired,
                })

        # ------------------------------------------------------------------
        # 3. Dashboard Login / Logout
        # ------------------------------------------------------------------
        if path == "/api/login":
            state = load_state()
            gw = state["gateway"]
            lmode = body.get("mode", "admin")
            if lmode == "admin":
                u = (body.get("username") or "").strip()
                p = body.get("password") or ""
                if u == gw.get("admin_user") and verify_password(p, gw.get("admin_salt", ""), gw.get("admin_pass_hash", "")):
                    sid = secrets.token_hex(24)
                    SESSIONS[sid] = {"role": "admin", "node_id": None, "exp": time.time() + 86400 * 7}
                    cookie = f"vampire_sid={sid}; Path=/; HttpOnly; SameSite=Lax; Max-Age=604800"
                    return self._send_json({"ok": True, "role": "admin"}, 200, set_cookie=cookie)
                return self._send_json({"error": "Invalid Dashboard username or password"}, 401)
            else:
                ntok = (body.get("token") or "").strip()
                node = find_node_by_token(state, ntok)
                if node:
                    sid = secrets.token_hex(24)
                    SESSIONS[sid] = {"role": "node", "node_id": node["id"], "exp": time.time() + 86400 * 7}
                    cookie = f"vampire_sid={sid}; Path=/; HttpOnly; SameSite=Lax; Max-Age=604800"
                    return self._send_json({"ok": True, "role": "node", "node_id": node["id"]}, 200, set_cookie=cookie)
                return self._send_json({"error": "Invalid Node Token"}, 401)

        if path == "/api/logout":
            cookie = "vampire_sid=; Path=/; HttpOnly; Max-Age=0"
            return self._send_json({"ok": True}, 200, set_cookie=cookie)

        # ------------------------------------------------------------------
        # 4. Authenticated Dashboard APIs
        # ------------------------------------------------------------------
        sess = self._get_session()
        if not sess:
            return self._send_json({"error": "Authentication required"}, 401)

        role = sess["role"]
        scoped_node = sess.get("node_id")

        try:
            with STATE_LOCK:
                state = load_state()

                if path == "/api/ssh":
                    nid = body.get("node_id") if role == "admin" else scoped_node
                    rule = op_ssh(state, nid, body.get("public"), body.get("local"))
                    save_state(state)
                    return self._send_json({"ok": True, "rule": rule})

                if path == "/api/rules":
                    target_node = body.get("node_id") if role == "admin" else scoped_node
                    if not target_node:
                        target_node = next(iter(state["nodes"].keys()))
                    rule, msg = op_add_rule(
                        state,
                        node_id=target_node,
                        name=body.get("name"),
                        proto=body.get("proto"),
                        ports_spec=body.get("ports"),
                        local_ip=body.get("local_ip", "127.0.0.1"),
                        local_port=body.get("local_port"),
                    )
                    save_state(state)
                    return self._send_json({"ok": True, "rule": rule, "message": msg})

                if path == "/api/rules/toggle":
                    rid = body.get("id")
                    for r in state["rules"]:
                        if r["id"] == rid:
                            if role != "admin" and r["node_id"] != scoped_node:
                                return self._send_json({"error": "Forbidden"}, 403)
                            r["enabled"] = not r.get("enabled", True)
                            save_state(state)
                            return self._send_json({"ok": True, "enabled": r["enabled"]})
                    return self._send_json({"error": "Rule not found"}, 404)

                if path == "/api/rules/delete":
                    rid = body.get("id")
                    port_spec = str(body.get("port") or "").strip().lower()
                    before = len(state["rules"])
                    if rid:
                        state["rules"] = [
                            r for r in state["rules"]
                            if not (r["id"] == rid and (role == "admin" or r["node_id"] == scoped_node))
                        ]
                        if len(state["rules"]) == before:
                            return self._send_json({"error": "Rule not found"}, 404)
                    elif port_spec in ("all", "0-65535", "0-max"):
                        target_nid = body.get("node_id") if role == "admin" else scoped_node
                        state["rules"] = [
                            r for r in state["rules"]
                            if not ((not target_nid or r["node_id"] == target_nid) and r["ports"] in ("0-65535", "all"))
                        ]
                        if target_nid and target_nid in state["nodes"]:
                            state["nodes"][target_nid]["auto_forward"] = False
                    elif port_spec:
                        target_nid = body.get("node_id") if role == "admin" else scoped_node
                        state["rules"] = [
                            r for r in state["rules"]
                            if not ((not target_nid or r["node_id"] == target_nid) and r["ports"] == port_spec)
                        ]
                    else:
                        return self._send_json({"error": "Rule id or port is required"}, 400)
                    save_state(state)
                    return self._send_json({"ok": True})

                if path == "/api/test-pages/add":
                    target_node = body.get("node_id") if role == "admin" else scoped_node
                    if not target_node:
                        target_node = next(iter(state["nodes"].keys()))
                    added = op_add_test_pages(state, target_node, body.get("ports"))
                    save_state(state)
                    ip = state["gateway"].get("public_ip", "GATEWAY_IP")
                    sample_url = f"http://{ip}:{added[0]}" if added else ""
                    return self._send_json({
                        "ok": True,
                        "added": added,
                        "message": f"Launched Test Page on port(s) {', '.join(map(str, added))}! Open {sample_url} in ~2 seconds.",
                    })

                if path == "/api/test-pages/remove":
                    target_node = body.get("node_id") if role == "admin" else scoped_node
                    if not target_node:
                        target_node = next(iter(state["nodes"].keys()))
                    op_remove_test_pages(state, target_node, body.get("port", "all"))
                    save_state(state)
                    return self._send_json({"ok": True})

                if path == "/api/ports/check":
                    target_node = body.get("node_id") if role == "admin" else scoped_node
                    if not target_node:
                        target_node = next(iter(state["nodes"].keys()))
                    state_snap = json.loads(json.dumps(state))
                    results = check_ports_live(state_snap, target_node, body.get("ports", ""))
                    return self._send_json({"ok": True, "results": results})

                # Admin-only endpoints below
                if role != "admin":
                    return self._send_json({"error": "Hosting Admin privileges required"}, 403)

                if path == "/api/gateway/mode":
                    new_mode = body.get("mode")
                    set_mode(state, new_mode)
                    save_state(state)
                    return self._send_json({"ok": True, "mode": new_mode})

                if path == "/api/nodes":
                    node = op_create_node(
                        state,
                        name=body.get("name"),
                        assigned_ports=body.get("assigned_ports"),
                        auto_forward=body.get("auto_forward", True),
                    )
                    save_state(state)
                    return self._send_json({"ok": True, "node": node})

                if path == "/api/nodes/assign":
                    nid = body.get("node_id")
                    norm = op_assign_node_ports(state, nid, body.get("assigned_ports"))
                    save_state(state)
                    return self._send_json({"ok": True, "assigned_ports": norm})

                if path == "/api/nodes/auto":
                    nid = body.get("node_id")
                    if nid not in state["nodes"]:
                        return self._send_json({"error": "Node not found"}, 404)
                    state["nodes"][nid]["auto_forward"] = bool(body.get("auto_forward"))
                    save_state(state)
                    return self._send_json({"ok": True})

                if path == "/api/nodes/delete":
                    nid = body.get("node_id")
                    if nid == "primary":
                        raise ValueError("Primary node cannot be deleted; edit its ports instead.")
                    if nid not in state["nodes"]:
                        return self._send_json({"error": "Node not found"}, 404)
                    del state["nodes"][nid]
                    state["rules"] = [r for r in state["rules"] if r.get("node_id") != nid]
                    save_state(state)
                    return self._send_json({"ok": True})

                if path == "/api/gateway/credentials":
                    new_u = (body.get("username") or "").strip()
                    new_p = body.get("password") or ""
                    if len(new_u) < 2 or len(new_p) < 4:
                        raise ValueError("Username (min 2 chars) and Password (min 4 chars) are required.")
                    salt, phash = hash_password(new_p)
                    state["gateway"]["admin_user"] = new_u
                    state["gateway"]["admin_salt"] = salt
                    state["gateway"]["admin_pass_hash"] = phash
                    save_state(state)
                    return self._send_json({"ok": True})

        except ValueError as ve:
            return self._send_json({"error": str(ve)}, 400)

        return self._send_json({"error": "Unknown endpoint"}, 404)


# ==============================================================================
# GATEWAY ADMIN TERMINAL CLI HELPER (USED BY `sudo vampire admin` & INSTALLER)
# ==============================================================================
def internal_api_call(method, path, payload=None):
    """Try live HTTP call to local running dashboard so memory + disk stay synced."""
    state = load_state()
    dport = state["gateway"].get("dashboard_port", 7500)
    url = f"http://127.0.0.1:{dport}{path}"
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("X-Vampire-Internal", ensure_internal_key())
    if data is not None:
        req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=2.0) as resp:
        return json.loads(resp.read().decode("utf-8"))


def run_cli(args):
    cmd = args[0] if args else "status"

    if cmd == "init-gateway":
        # init-gateway <public_ip> <mode> <admin_user> <admin_pass> [first_shared_ports]
        pub_ip = args[1]
        mode = args[2] if args[2] in ("dedicated", "shared") else "dedicated"
        admin_user = args[3] or "admin"
        admin_pass = args[4] or "vampire123"
        first_ports = args[5] if len(args) > 5 else ""

        state = load_state() if os.path.exists(STATE_FILE) else default_state()
        salt, phash = hash_password(admin_pass)
        gw = state["gateway"]
        gw["public_ip"] = pub_ip
        set_mode(state, mode)
        gw["bind_port"] = 20000
        gw["dashboard_port"] = 7500
        gw["success_port"] = 8080
        gw["admin_user"] = admin_user
        gw["admin_salt"] = salt
        gw["admin_pass_hash"] = phash

        if "primary" not in state["nodes"]:
            state["nodes"]["primary"] = default_state()["nodes"]["primary"]

        if mode == "dedicated":
            state["nodes"]["primary"].setdefault("assigned_ports", "0-65535")
            state["nodes"]["primary"]["auto_forward"] = True
        else:
            if first_ports.strip():
                norm = op_assign_node_ports(state, "primary", first_ports)
                state["nodes"]["primary"]["assigned_ports"] = norm
            elif state["nodes"]["primary"]["assigned_ports"] == "0-65535":
                op_assign_node_ports(state, "primary", "8080,25565")
            state["nodes"]["primary"]["auto_forward"] = True

        ensure_internal_key()
        save_state(state)
        print(json.dumps({
            "frp_master_token": gw["frp_master_token"],
            "frp_internal_port": gw["frp_internal_port"],
            "frp_internal_pass": gw["frp_internal_pass"],
            "primary_token": state["nodes"]["primary"]["token"],
            "primary_ports": state["nodes"]["primary"]["assigned_ports"],
        }))
        return 0

    if cmd == "summary":
        try:
            ov = internal_api_call("GET", "/api/overview")
        except Exception:
            st = load_state()
            ov = {"gateway": st["gateway"], "nodes": st["nodes"], "rules": st["rules"], "node_traffic": {}, "traffic": GLOBAL_TRAFFIC}

        gw = ov["gateway"]
        print(f"  Gateway IP:     {gw.get('public_ip')}   |   Dashboard: http://{gw.get('public_ip')}:7500")
        print(f"  IPv4 Mode:      {gw.get('mode', 'dedicated').upper()} IPv4")
        print(f"  Admin Login:    {gw.get('admin_user') or 'configured'}")
        print(f"  Reserved Ports: 2244 (Program), 7500 (FRP/Dashboard) & 20000 (IPv4 Tunnel) -- DO NOT USE")
        print("-" * 80)
        print(f"  {'NODE ID':<18} {'NAME':<18} {'STATUS':<10} {'ASSIGNED PORTS':<22} {'TRAFFIC IN/OUT'}")
        print("-" * 80)
        now = time.time()
        for nid, n in ov.get("nodes", {}).items():
            online = "ONLINE" if (now - (n.get("last_seen") or 0)) < 25 else "WAITING"
            nt = (ov.get("node_traffic") or {}).get(nid) or {}
            tin = nt.get("traffic_in", 0) // (1024 * 1024)
            tout = nt.get("traffic_out", 0) // (1024 * 1024)
            print(f"  {nid:<18} {n.get('name','')[:17]:<18} {online:<10} {n.get('assigned_ports',''):<22} {tin}MB / {tout}MB")
        print("-" * 80)
        return 0

    if cmd == "create-node":
        # create-node <name> <assigned_ports>
        name = args[1]
        ports = args[2]
        try:
            res = internal_api_call("POST", "/api/nodes", {"name": name, "assigned_ports": ports, "auto_forward": True})
            node = res["node"]
        except urllib.error.HTTPError as he:
            err = json.loads(he.read().decode("utf-8")).get("error", str(he))
            print(f"ERROR: {err}", file=sys.stderr)
            return 1
        except Exception:
            state = load_state()
            node = op_create_node(state, name, ports, True)
            save_state(state)
        st = load_state()
        ip = st["gateway"]["public_ip"]
        url = st["gateway"].get("install_url", "https://iproute.vampirenodes.in")
        print(f"\n[OK] Created Node '{node['name']}' (ID: {node['id']})")
        print(f"  Assigned Ports: {node['assigned_ports']}")
        print(f"  Node Token:     {node['token']}")
        print(f"  1-Command Node Setup:")
        print(f"    curl -sSL {url} | sudo bash -s -- node --server {ip} --token {node['token']}\n")
        return 0

    if cmd == "assign-ports":
        nid, ports = args[1], args[2]
        try:
            res = internal_api_call("POST", "/api/nodes/assign", {"node_id": nid, "assigned_ports": ports})
            norm = res["assigned_ports"]
        except urllib.error.HTTPError as he:
            err = json.loads(he.read().decode("utf-8")).get("error", str(he))
            print(f"ERROR: {err}", file=sys.stderr)
            return 1
        except Exception:
            state = load_state()
            norm = op_assign_node_ports(state, nid, ports)
            save_state(state)
        print(f"[OK] Node '{nid}' assigned ports updated to: {norm}")
        return 0

    if cmd == "set-mode":
        mode = args[1].lower()
        try:
            internal_api_call("POST", "/api/gateway/mode", {"mode": mode})
        except urllib.error.HTTPError as he:
            print(json.loads(he.read())["error"], file=sys.stderr)
            return 1
        except urllib.error.URLError:
            state = load_state()
            set_mode(state, mode)
            save_state(state)
        print(f"[OK] Gateway IPv4 mode set to: {mode.upper()} IPv4")
        return 0

    if cmd == "delete-node":
        nid = args[1]
        try:
            internal_api_call("POST", "/api/nodes/delete", {"node_id": nid})
        except urllib.error.HTTPError as he:
            err = json.loads(he.read().decode("utf-8")).get("error", str(he))
            print(f"ERROR: {err}", file=sys.stderr)
            return 1
        except Exception:
            state = load_state()
            state["nodes"].pop(nid, None)
            state["rules"] = [r for r in state["rules"] if r.get("node_id") != nid]
            save_state(state)
        print(f"[OK] Node '{nid}' removed.")
        return 0

    if cmd == "set-credentials":
        u, p = args[1], args[2]
        try:
            internal_api_call("POST", "/api/gateway/credentials", {"username": u, "password": p})
        except Exception:
            state = load_state()
            salt, phash = hash_password(p)
            state["gateway"]["admin_user"] = u
            state["gateway"]["admin_salt"] = salt
            state["gateway"]["admin_pass_hash"] = phash
            save_state(state)
        print(f"[OK] Dashboard login updated for user '{u}'.")
        return 0

    if cmd == "add-rule":
        # add-rule <node_id> <ports> <proto>
        nid, ports, proto = args[1], args[2], (args[3] if len(args) > 3 else "both")
        try:
            res = internal_api_call("POST", "/api/rules", {"node_id": nid, "name": f"CLI {ports}", "ports": ports, "proto": proto})
            print("[OK] " + res.get("message", "Rule added."))
        except urllib.error.HTTPError as he:
            err = json.loads(he.read().decode("utf-8")).get("error", str(he))
            print(f"ERROR: {err}", file=sys.stderr)
            return 1
        return 0

    print(f"Unknown CLI command: {cmd}", file=sys.stderr)
    return 1


def run_server():
    signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
    signal.signal(signal.SIGINT, lambda *_: os._exit(0))
    ensure_internal_key()
    state = load_state()
    port = int(os.environ.get("VAMPIRE_DASHBOARD_PORT", state["gateway"].get("dashboard_port", 7500)))
    bind_addr = os.environ.get("VAMPIRE_DASHBOARD_BIND", "0.0.0.0")

    t = threading.Thread(target=traffic_collector_loop, daemon=True)
    t.start()

    srv = ThreadedHTTPServer((bind_addr, port), DashboardHandler)
    print(f"[Vampire Dashboard] Listening on http://{bind_addr}:{port} (Reserved ports: 2244, 7500, 20000)")
    srv.serve_forever()


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "cli":
        try:
            sys.exit(run_cli(sys.argv[2:]))
        except ValueError as err:
            sys.exit(str(err))
    run_server()
