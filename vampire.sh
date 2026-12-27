#!/usr/bin/env bash
# ==============================================================================
#  _   _                 _           _   _           _   _
# | | | | __ _ _ __ ___ | |__   ___ | | | | ___  ___| |_(_)_ __   __ _
# | | | |/ _` | '_ ` _ \| '_ \ / _ \| | | |/ _ \/ __| __| | '_ \ / _` |
# \ \_/ / (_| | | | | | | |_) |  __/| |_| | (_) \__ \ |_| | | | | (_| |
#  \___/ \__,_|_| |_| |_|_.__/ \___| \___/ \___/|___/\__|_|_| |_|\__, |
#                                                                  |___/
#  VAMPIRE HOSTING v3.0.0 -- 1-COMMAND 24/7 HIGH-PERFORMANCE IP ROUTER
#  Custom Vampire Dashboard (:7500), Dedicated & Shared IPv4, 0-Max TCP/UDP
#  GitHub: https://github.com/VampireHQ/vampire-ip-routing
# ==============================================================================

set -euo pipefail

VAMPIRE_DIR="/etc/vampire"
BIN_DIR="/usr/local/bin"
FRP_VERSION="0.58.1"
DEFAULT_BIND_PORT="20000"
DASHBOARD_PORT="7500"
FRP_INTERNAL_PORT="17500"
VAMPIRE_VERSION="3.1.0"
INSTALL_URL="https://iproute.vampirenodes.in"

RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
PURPLE='\033[0;35m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

banner() {
  echo -e "${PURPLE}${BOLD}"
  cat << "BANNER"
  __   __                    _              _    _           _   _
  \ \ / /_ _ _ __ ___  _ __(_)_ __   ___  | |__| | ___  ___| |_(_)_ __   __ _
   \ V / _` | '_ ` _ \| '_ \ | '__/ _ \ | '_ \| |/ _ \/ __| __| | '_ \ / _` |
    | | (_| | | | | | | |_) | | | |  __/ | | | | | (_) \__ \ |_| | | | | (_| |
    |_|\__,_|_| |_| |_| .__/|_|_|  \___| |_| |_|_|\___/|___/\__|_|_| |_|\__, |
                       |_|   24/7 IP ROUTER v3.0                          |___/
BANNER
  echo -e "${CYAN}  Custom Vampire Dashboard (:7500)  |  Dedicated & Shared IPv4  |  vampirenodes.in${NC}"
  echo -e "================================================================================\n"
}

print_reserved_warning() {
  echo -e "${YELLOW}${BOLD}  ⚠️  IMPORTANT — RESERVED SYSTEM PORTS (DO NOT USE FOR APPS/FORWARDING):${NC}"
  echo -e "     ${RED}${BOLD}* Port 2244${NC}  — In use to run the program"
  echo -e "     ${RED}${BOLD}* Port 7500${NC}  — Reserved for our FRP / Vampire Port Management Dashboard"
  echo -e "     ${RED}${BOLD}* Port 20000${NC} — Reserved to run the IPv4 Routing Tunnel"
}

log_info()  { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[!!]${NC} $*"; }
log_error() { echo -e "${RED}[XX]${NC} $*" >&2; }
log_step()  { echo -e "${CYAN}[->]${NC} $*"; }

tty_read() {
  local prompt="$1" varname="$2" secret="${3:-false}"
  local val=""
  if [ -e /dev/tty ]; then
    if [ "$secret" = "true" ]; then
      read -rs -p "$prompt" val </dev/tty 2>/dev/null || true
      echo "" >/dev/tty 2>/dev/null || echo ""
    else
      read -r -p "$prompt" val </dev/tty 2>/dev/null || true
    fi
  fi
  printf -v "$varname" '%s' "$val"
}

check_root() {
  if [ "$EUID" -ne 0 ]; then
    log_error "Please run as root: sudo vampire $*"
    exit 1
  fi
}

detect_arch() {
  case "$(uname -m)" in
    x86_64)        echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    armv7l)        echo "arm"   ;;
    *)             echo "amd64" ;;
  esac
}

detect_public_ip() {
  curl -s4 --connect-timeout 4 https://api.ipify.org 2>/dev/null || \
  curl -s4 --connect-timeout 4 https://icanhazip.com  2>/dev/null || \
  curl -s4 --connect-timeout 4 https://ip.sb           2>/dev/null || \
  ip route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+' || \
  echo "127.0.0.1"
}

install_dependencies() {
  mkdir -p "$BIN_DIR" "$VAMPIRE_DIR" "$VAMPIRE_DIR/dashboard"
  log_step "Installing system dependencies..."
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
      curl wget tar openssl python3 jq net-tools iproute2 >/dev/null 2>&1 || true
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q curl wget tar openssl python3 jq net-tools iproute >/dev/null 2>&1 || true
  elif command -v apk >/dev/null 2>&1; then
    apk add --quiet curl wget tar openssl python3 jq net-tools iproute2 >/dev/null 2>&1 || true
  fi
}

download_engine() {
  local mode="$1"
  if [ -f "$BIN_DIR/$mode" ]; then
    log_info "Tunnel binary ${mode} already installed."
    return 0
  fi
  log_step "Downloading Vampire Tunnel Engine (${mode} v${FRP_VERSION})..."
  local arch; arch=$(detect_arch)
  local tmp_dir; tmp_dir=$(mktemp -d)
  local url="https://github.com/fatedier/frp/releases/download/v${FRP_VERSION}/frp_${FRP_VERSION}_linux_${arch}.tar.gz"

  wget -qO "$tmp_dir/frp.tar.gz" "$url" 2>/dev/null || \
  curl -sSL "$url" -o "$tmp_dir/frp.tar.gz" || {
    log_error "Failed to download ${mode}. Check your internet connection."
    rm -rf "$tmp_dir"; exit 1
  }

  tar -zxf "$tmp_dir/frp.tar.gz" -C "$tmp_dir"
  cp "$tmp_dir/frp_${FRP_VERSION}_linux_${arch}/$mode" "$BIN_DIR/"
  chmod +x "$BIN_DIR/$mode"
  rm -rf "$tmp_dir"
  log_info "Installed $mode to $BIN_DIR/$mode"
}

install_vampire_cmd() {
  log_step "Updating vampire CLI in $BIN_DIR/vampire..."
  if [ -f "$0" ] && [ "$0" != "$BIN_DIR/vampire" ] && head -n 5 "$0" 2>/dev/null | grep -q "bash"; then
    cp -f "$0" "$BIN_DIR/vampire" 2>/dev/null || true
  else
    if curl -fsSL "$INSTALL_URL" -o "$BIN_DIR/vampire.tmp" 2>/dev/null && head -n 2 "$BIN_DIR/vampire.tmp" | grep -q "bash"; then
      mv -f "$BIN_DIR/vampire.tmp" "$BIN_DIR/vampire"
    else
      rm -f "$BIN_DIR/vampire.tmp"
    fi
  fi
  chmod +x "$BIN_DIR/vampire" 2>/dev/null || true
}

# ==============================================================================
# DEPLOY EMBEDDED VAMPIRE DASHBOARD (:7500) & NODE AGENT
# ==============================================================================
deploy_dashboard_files() {
  mkdir -p "$VAMPIRE_DIR/dashboard"
  cat > "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" << 'VAMPIRE_DASH_PY_EOF'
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
import ipaddress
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
# Accept typographic dashes copied from browsers and chat clients.
PORT_DASHES = str.maketrans({c: "-" for c in "‐‑‒–—―−﹘﹣－"})


def parse_port_ranges(spec, reject_explicit_reserved=True):
    """
    Parse a port specification like:
      "25565", "80,443,30000-30050", "0-65535", "0-max", "all"
    Returns: (ranges_list_of_tuples, skipped_reserved_list, is_all_max)
    Raises ValueError on invalid input or explicit reserved port usage.
    """
    if spec is None:
        raise ValueError("Port specification is required.")
    raw = str(spec).translate(PORT_DASHES).strip().lower()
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
        "rules": [],
        "resellers": {},
        "api_keys": {},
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
                st = json.load(f)
            # Only retire the installer-created page. Keep user rules on 8080.
            st["rules"] = [r for r in st["rules"] if r.get("id") != "rule-success-8080"]
            st.setdefault("resellers", {})
            st.setdefault("api_keys", {})
            st["gateway"].pop("success_port", None)
            return st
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
    if not isinstance(token,str) or not token or not token.isascii():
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
  <style>
* { box-sizing:border-box; margin:0; padding:0 }
:root { color-scheme:dark; --bg:#0a1018; --card:#111b27; --border:#263344; --muted:#9caec2; --dim:#8194aa; --cyan:#54e2c5; --mono:Consolas,monospace; --purple:#aaa4ff; --green:#5cdeb0; --amber:#fac67a }
body { background:var(--bg); color:#eef4fb; font:14px/1.5 "Segoe UI",system-ui,sans-serif }
.hidden,.alert-msg { display:none!important }
.alert-msg.alert-ok,.alert-msg.alert-err { display:block!important; padding:12px 16px; background:#123531; color:#91efd6; border-radius:9px; margin-bottom:16px; overflow-wrap:anywhere }
.alert-msg.alert-err { background:#41222d; color:#ffbcc7 }
#global-msg { position:sticky; top:10px; z-index:5 }
button,input,select { font:inherit; color:inherit }
button,a { cursor:pointer; text-decoration:none }
button { border:0; background:none }
button:disabled { opacity:.6; cursor:wait }
:focus-visible { outline:2px solid var(--cyan); outline-offset:3px }
.mono,.mono-input,code { font:13px/1.55 var(--mono); overflow-wrap:anywhere }
#app-view { margin-left:212px; padding:28px clamp(18px,3vw,54px) 50px; max-width:1680px }
.sidebar { position:fixed; inset:0 auto 0 0; width:212px; background:#0d1520; border-right:1px solid var(--border); padding:29px 16px; display:flex; flex-direction:column; overflow:auto }
.logo { display:flex; gap:10px; align-items:center; font-size:22px; font-weight:750; letter-spacing:-.8px; margin:0 8px }
.logo svg { width:34px; height:34px }
.eyebrow { text-transform:uppercase; color:var(--dim); letter-spacing:1.8px; font-size:10px; font-weight:700; margin:36px 12px 12px }
.nav-tabs { display:grid; gap:6px }
.nav-btn { display:flex; align-items:center; gap:11px; color:var(--muted); font-weight:550; padding:11px 12px; border-radius:9px }
.nav-btn svg { width:18px; height:18px; flex:none }
.nav-btn:hover,.btn-outline:hover { background:#223248; color:white }
.nav-btn.active,.port-types [aria-pressed=true],.auth-tab.active { background:#153936; color:#76eed3 }
.side-bottom { margin-top:auto; padding:24px 6px 0; display:grid; gap:11px; color:var(--muted); font-size:12px }
.side-bottom a { color:var(--cyan) }
.topbar,.card-header,.quick-bar,.quick-actions,.chart-legend,.topbar-left,.port-key { display:flex; align-items:center; gap:10px; flex-wrap:wrap }
.topbar,.card-header,.quick-bar { justify-content:space-between; margin-bottom:18px }
h1 { font-size:clamp(24px,2.3vw,34px); font-weight:650; letter-spacing:-1px }
.hint,.stat-sub,.preview,.chart-legend { color:var(--muted); font-size:13px; overflow-wrap:anywhere }
.preview { color:var(--cyan) }
.preview.invalid { color:#ff9fae }
.preview:not(:empty) { margin:10px 0 }
.badge { display:inline-flex; align-items:center; gap:7px; font:600 12px/1.5 "Segoe UI",sans-serif; padding:4px 9px; border-radius:7px; background:#233248; color:#c2d5ec }
.badge-green { background:#143932; color:#7aeccb }
.badge-red { background:#412531; color:#ffafbf }
.badge-purple { background:#292846; color:#c6bfff }
.badge-cyan { color:#91dbff; background:#153044 }
.dot { width:7px; height:7px; background:currentColor; border-radius:50% }
.stats-grid { display:grid; grid-template-columns:repeat(4,minmax(0,1fr)); gap:14px; margin-bottom:20px }
.stat-card,.card,.port-dialog,#login-view { background:var(--card); border:1px solid var(--border); border-radius:14px; padding:21px; min-width:0 }
.stat-card { padding:16px 18px; font-variant-numeric:tabular-nums }
.stat-label { color:#bfd0e3; font-size:13px; display:flex; align-items:center; gap:8px }
.stat-label svg { width:17px; height:17px; color:var(--cyan) }
.stat-card:nth-child(2) svg { color:#b9a8ff }
.stat-val { font-size:clamp(20px,2vw,30px); font-weight:650; letter-spacing:-.7px; margin:4px 0; overflow-wrap:anywhere }
.card { margin-bottom:18px }
.card-title,h2 { font-size:18px; letter-spacing:-.35px; font-weight:650 }
.card-header>div,.field { min-width:0; max-width:100%; flex-wrap:wrap }
.form-grid { display:grid; gap:15px; grid-template-columns:repeat(auto-fit,minmax(min(192px,100%),1fr)); align-items:end }
.field { display:grid; gap:6px }
.field label { font-weight:550; color:#c0cede; font-size:13px }
input,select { width:100%; min-width:0; background:#0b131d; border:1px solid #324255; border-radius:8px; height:41px; padding:0 11px }
input::placeholder { color:#7f93a9 }
.btn,.auth-tab { display:inline-flex; align-items:center; justify-content:center; border-radius:8px; font:600 14px/1.35 "Segoe UI",sans-serif; min-height:41px; padding:9px 15px; background:var(--cyan); color:#08221e; transition:background .16s }
.btn:hover { background:#8df1dc }
.btn-outline,.auth-tab { border:1px solid #324359; background:#192535; color:#d3deec }
.btn-crimson { background:#392432; color:#ffafbf }
.btn-crimson:hover { background:#592537 }
.btn-sm { font-size:12px; min-height:32px; padding:6px 11px }
.quick-bar { background:#162434; padding:12px 16px; border-radius:10px }
.port-types { gap:5px; margin-bottom:16px }
.port-types [aria-pressed=true] { border-color:#337469 }
.chart-box { background:repeating-linear-gradient(0deg,#2a3849 0 1px,transparent 1px 30px); height:120px }
.chart-legend { gap:16px }
.table-wrap { overflow:auto }
table { width:100%; border-collapse:collapse; font-size:13px }
th,td { text-align:left; padding:13px 10px; border-bottom:1px solid var(--border) }
th { color:var(--muted); font-size:12px; font-weight:550; background:#162332 }
td { overflow-wrap:anywhere }
td .btn { white-space:nowrap }
tr:last-child td { border-bottom:0 }
tr:hover td { background:#142130 }
#login-view,.port-dialog { margin:auto; padding:28px; color:inherit; width:min(440px,94vw); box-shadow:0 24px 70px #0005 }
#login-view { margin:12vh auto 0 }
.brand .logo { justify-content:center; margin-bottom:10px }
.brand p { text-align:center; color:var(--muted) }
.auth-tabs { display:grid; grid-template-columns:1fr 1fr; gap:6px; margin:24px 0 }
.port-dialog::backdrop { background:#050b14c9; backdrop-filter:blur(5px) }
.port-dialog form { display:grid; gap:15px }
.port-dialog .quick-actions { justify-content:flex-end }
#install-text { display:block; white-space:pre-wrap; background:#080f18; padding:14px; margin:18px 0; user-select:all }
.port-track { position:relative; margin:16px 0 9px; height:14px; background:#29384b; border-radius:6px; overflow:hidden }
.port-track span { position:absolute; height:100%; border-right:1px solid var(--card) }
.port-key { gap:8px 20px; font-size:13px; color:#c8d6e6 }
.port-key span { overflow-wrap:anywhere }
.port-key i { display:inline-block; width:9px; height:9px; border-radius:3px; margin-right:6px }
.resource-row { display:flex; gap:14px; align-items:center; justify-content:space-between; flex-wrap:wrap; border-top:1px solid var(--border); padding:14px 0 }
.resource-row>div { overflow-wrap:anywhere; min-width:0 }
#key-list { margin-top:18px }
#node-create-card.hidden { display:none!important }
#new-node-form h2 { margin-bottom:14px }
@media(max-width:1100px) {
 .sidebar { position:static; width:auto; padding:0; background:none; border:0; overflow:visible; margin-bottom:24px }
 #app-view { margin:0; padding:18px }
 .sidebar .logo { margin:0 0 16px }
 .side-bottom { position:absolute; right:18px; top:20px; display:flex; align-items:center; padding:0 }
 .side-bottom p,.eyebrow { display:none }
 .nav-tabs { display:flex; flex-wrap:wrap; border-bottom:1px solid var(--border); padding-bottom:10px }
 .stat-card { padding:12px }
}
@media(max-width:760px) {
 #app-view { padding:12px }
 .sidebar { margin-bottom:14px }
 .side-bottom { top:13px; right:12px }
 .side-bottom a { display:none }
 .nav-tabs { display:grid; grid-template-columns:repeat(2,1fr); gap:4px }
 .nav-btn { font-size:13px; padding:9px 6px; gap:7px }
 .stats-grid { grid-template-columns:1fr 1fr; gap:8px; margin-bottom:12px }
 .form-grid { grid-template-columns:minmax(0,1fr) }
 .field { grid-column:auto!important }
 input,select { font-size:16px }
 .stat-label,.stat-sub { font-size:12px }
 .card { padding:14px; margin-bottom:12px }
 .quick-actions { gap:5px }
 .btn-sm { padding:7px 9px }
 #panel-nodes thead { display:none }
 #panel-nodes tr { display:grid; grid-template-columns:repeat(2,minmax(0,1fr)); padding:10px 0; border-top:1px solid var(--border) }
 #panel-nodes td { padding:7px 3px; border:0 }
 #panel-nodes table,#nodes-tbody { display:block }
 .chart-legend { gap:8px }
}
  </style>
</head>
<body>
  <div class="wrap">
    <!-- LOGIN VIEW -->
    <div id="login-view" class="hidden">
      <div class="brand">
        <div class="logo"><svg viewBox="0 0 36 36" aria-hidden="true"><rect width="36" height="36" rx="10" fill="#54e2c5"/><path fill="#0c2026" d="M4 9l10 4 4 9 4-9 10-4-5 9-4 1-5 10-5-10-4-1z"/></svg>Vampire</div>
        <p>Sign in to manage your gateway</p>
      </div>
      <div class="auth-tabs">
        <button class="auth-tab active" id="tab-admin-login" onclick="setAuthMode('admin')">Hosting Admin</button>
        <button class="auth-tab" id="tab-node-login" onclick="setAuthMode('node')">Node / Reseller</button>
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
            <label>Node token or reseller key</label>
            <input type="password" id="login-token" class="mono-input" placeholder="Paste access token">
          </div>
        </div>
        <button type="submit" class="btn" style="width:100%; padding:12px;">Sign In to Vampire Dashboard</button>
      </form>
    </div>

    <!-- MAIN APP VIEW -->
    <div id="app-view" class="hidden">
      <aside class="sidebar"><div class="logo"><svg viewBox="0 0 36 36" aria-hidden="true"><rect width="36" height="36" rx="10" fill="#54e2c5"/><path fill="#0c2026" d="M4 9l10 4 4 9 4-9 10-4-5 9-4 1-5 10-5-10-4-1z"/></svg>Vampire</div><div class="eyebrow">Workspace</div><nav class="nav-tabs"><button class="nav-btn active" id="nav-ports" onclick="switchTab('ports')"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 7h18l-4-4m4 14H3l4 4M3 7l4 4m14 6-4-4"/></svg>Port forwarding</button>
<button class="nav-btn" id="nav-nodes" onclick="switchTab('nodes')"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 4h18v6H3zM3 14h18v6H3zM7 7h1m-1 10h1"/></svg>Nodes & IPv4</button>
<button class="nav-btn" id="nav-checker" onclick="switchTab('checker')"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M2 12h5l3-8 4 16 3-8h5"/></svg>Diagnostics</button>
<button class="nav-btn" id="nav-settings" onclick="switchTab('settings')"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 7h6m4 0h8M3 17h10m4 0h4M9 5h4v4H9zM13 15h4v4h-4z"/></svg>Settings</button>
</nav>
        <div class="side-bottom">
          <p>Protected ports<br>2244, 7500, 17400, 17500 and 20000</p>
          <button class="btn btn-outline btn-sm" onclick="doLogout()">Sign out</button>
        </div>
      </aside>
      <header class="topbar">
        <div><h1 id="page-title">Port forwarding</h1><div class="hint" id="ip-badge"></div></div>
        <div class="topbar-left"><span class="badge" id="mode-badge"></span><span class="badge" id="engine-badge"></span></div>
      </header>

      <!-- LIVE STATS OVERVIEW -->
      <div class="stats-grid">
        <div class="stat-card">
          <div class="stat-label"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3v17m-7-7 7 7 7-7"/></svg>Inbound</div>
          <div class="stat-val" id="stat-in-speed">0 B/s</div>
          <div class="stat-sub">Total In: <span id="stat-in-total">0 B</span></div>
        </div>
        <div class="stat-card">
          <div class="stat-label"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 21V4m-7 7 7-7 7 7"/></svg>Outbound</div>
          <div class="stat-val" id="stat-out-speed">0 B/s</div>
          <div class="stat-sub">Total Out: <span id="stat-out-total">0 B</span></div>
        </div>
        <div class="stat-card">
          <div class="stat-label"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M2 12h5l3-8 4 16 3-8h5"/></svg>Connections</div>
          <div class="stat-val" id="stat-conns">0</div>
          <div class="stat-sub">TCP and UDP sessions</div>
        </div>
        <div class="stat-card">
          <div class="stat-label"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M4 4h16v6H4zM4 14h16v6H4z"/></svg>Active proxies</div>
          <div class="stat-val" id="stat-proxies">0</div>
          <div class="stat-sub" id="stat-nodes-sub">Nodes Connected: 0</div>
        </div>
      </div>

      <div role="status" id="global-msg" class="alert-msg"></div>

      <!-- TAB 1: PORT MANAGEMENT & PER-PORT TRAFFIC -->
      <div id="panel-ports">
        <!-- LIVE BANDWIDTH GRAPH -->
        <div class="card">
          <div class="card-header" style="margin-bottom:10px;">
            <div class="card-title">Bandwidth</div>
            <div class="chart-legend">
              <span><strong style="color:#38bdf8;">●</strong> Inbound</span>
              <span><strong style="color:#c084fc;">●</strong> Outbound</span>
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
              <div class="card-title">Create a forwarding rule</div>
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
            <div class="card-title">Forwarding rules</div>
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
            <div class="card-title">Live port traffic</div>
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
              <div class="card-title">Check connectivity</div>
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
              <div class="card-title">Test pages</div>
              <div style="font-size:0.84rem; color:var(--muted); margin-top:3px;">
                Test pages are off by default. Start HTTP and UDP echo on a free assigned port here or run <code>sudo vampire test 8080</code> on the node. Stop all tests on that node with <code>sudo vampire test disable</code>.
              </div>
            </div>
            <button class="btn btn-crimson btn-sm" onclick="removeTestPage('all')">Stop tests on selected node</button>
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
              <div class="card-title">IPv4 allocation</div>
              <div style="font-size:0.84rem; color:var(--muted); margin-top:3px;">
                <span id="pool-help">Each VPS needs its own port range.</span>
              </div>
            </div>
            <div class="quick-actions" id="mode-picker">
              <button class="btn btn-outline btn-sm" id="btn-mode-dedicated" onclick="setGatewayMode('dedicated')">Dedicated IPv4</button>
              <button class="btn btn-outline btn-sm" id="btn-mode-shared" onclick="setGatewayMode('shared')">Shared IPv4</button>
              <button class="btn btn-outline btn-sm" id="btn-mode-reseller" onclick="setGatewayMode('reseller')">Hosting Shared Reseller</button>
            </div>
          </div>

          <div id="pool"></div>
          <p class="hint" style="margin-top:12px">Protected ports are skipped. Narrow the primary assignment first if all ports are in use.</p>
        </div>

        <section class="card hidden" id="reseller-control">
          <div class="card-header">
            <div><div class="card-title">Reseller pools</div>
            <p class="hint">Reserve ports for each hosting provider. Its key works in the dashboard and API.</p></div>
            <button class="btn btn-sm" onclick="editReseller()">+ New reseller</button>
          </div>
          <div id="pool-list"></div>
        </section>
        <div class="card" id="node-create-card">
          <form id="new-node-form" onsubmit="createNode(event)">
            <h2>Add a VPS</h2>
            <div class="form-grid" style="margin-bottom:14px">
              <div class="field hidden" id="node-owner-field">
                <label for="node-owner">Allocate from</label><select id="node-owner"></select>
              </div>
              <div class="field">
                <label for="allocation-kind">Port selection</label>
                <select id="allocation-kind" onchange="selectPortMethod()">
                  <option value="manual">Choose a range</option><option value="auto">Find a free block</option>
                </select>
              </div>
            </div>
            <div id="new-preview" class="preview" aria-live="polite"></div>
            <div class="form-grid">
              <div class="field">
                <label>Node name</label>
                <input type="text" id="new-node-name" placeholder="e.g. Customer-MC-01">
              </div>
              <div class="field hidden" id="count-wrap">
                <label for="port-count">Number of ports</label>
                <input type="number" id="port-count" min="1" max="65535" value="10" disabled required>
              </div>
              <div class="field" id="range-wrap">
                <label>Assigned ports (TCP &amp; UDP)</label>
                <input type="text" id="new-node-ports" class="mono-input" placeholder="8907-9987, 25565" required oninput="preview(this.value, 'new-preview')">
              </div>
              <div class="field">
                <label>Auto-forward open ports</label>
                <select id="new-node-auto">
                  <option value="true">Enabled</option>
                  <option value="false">Manual rules only</option>
                </select>
              </div>
              <div class="field">
                <button type="submit" class="btn btn-green">Create VPS</button>
              </div>
            </div>
          </form>
        </div>

        <div class="card">
          <div class="card-header">
            <div class="card-title">Registered nodes</div>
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
                  <th>Actions</th>
                </tr>
              </thead>
              <tbody id="nodes-tbody"></tbody>
            </table>
          </div>
        </div>
      </div>

      <!-- TAB 3: SETTINGS (ADMIN) -->
      <div id="panel-settings" class="hidden">
        <section class="card">
          <div class="card-header"><div><h2>Provisioning API keys</h2>
          <p class="hint">Admin keys manage all reseller pools, nodes and rules. Give customers their own reseller key instead.</p></div></div>
          <form class="form-grid" onsubmit="createKey(event)">
            <div class="field"><label for="key-name">Key name</label><input id="key-name" maxlength="48" required placeholder="Billing panel"></div>
            <button class="btn">Generate API key</button>
          </form>
          <div id="key-list"></div>
          <p class="hint" style="margin-top:16px">Use HTTPS or a private connection. Send <code>Authorization: Bearer &lt;key&gt;</code> with <code>GET /api/overview</code> or <code>POST /api/nodes</code>.</p>
        </section>
        <div class="card" style="max-width:560px;">
          <div class="card-header">
            <div class="card-title">Dashboard login</div>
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

  <dialog class="port-dialog" id="reseller-edit" aria-labelledby="rs-title">
    <form onsubmit="saveReseller(event)">
      <h2 id="rs-title">New reseller</h2>
      <div class="field"><label for="rs-name">Hosting provider</label><input id="rs-name" required maxlength="48" placeholder="North Hosting"></div>
      <div class="field"><label for="rs-ports">Reserved ports</label><input id="rs-ports" required placeholder="40000-44999" oninput="preview(this.value,'rs-preview')"></div>
      <p class="hint">Only this reseller can allocate VPS ports inside this pool. Admins can manage it on their behalf.</p>
      <div class="preview" id="rs-preview" role="status"></div>
      <div class="quick-actions"><button class="btn btn-outline" type="button" onclick="byId('reseller-edit').close()">Cancel</button><button class="btn">Save pool</button></div>
    </form>
  </dialog>
  <dialog class="port-dialog" id="secret-dialog" aria-labelledby="secret-title" onclose="byId('secret-value').value=''">
    <h2 id="secret-title"></h2>
    <p class="hint">Save this key now. It will only be displayed once. Use a protected connection and store the key privately.</p>
    <input id="secret-value" class="mono" readonly onclick="this.select()" style="margin:15px 0">
    <div class="quick-actions"><button class="btn btn-outline" onclick="byId('secret-dialog').close()">Done</button><button class="btn" onclick="copyKey(this)" id="copy-key">Copy key</button></div>
  </dialog>
  <dialog class="port-dialog" id="install" aria-label="Connect node">
    <h2>Connect node</h2>
    <p class="hint">Run on the node. This command contains its private token.</p>
    <code id="install-text"></code>
    <div class="quick-actions">
      <button class="btn btn-outline" onclick="byId('install').close()">Close</button>
      <button class="btn" onclick="copyInstall(this)" id="copy-install">Copy command</button>
    </div>
  </dialog>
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
    const scopedHistory = [];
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

    let alertTimer;
    function showMsg(text, isErr) {
      clearTimeout(alertTimer);
      const el = document.getElementById('global-msg');
      el.textContent = text;
      el.className = 'alert-msg ' + (isErr ? 'alert-err' : 'alert-ok');
      alertTimer = setTimeout(() => { el.className = 'alert-msg'; }, 5000);
    }

    function setAuthMode(m) {
      authMode = m;
      document.getElementById('tab-admin-login').classList.toggle('active', m === 'admin');
      document.getElementById('tab-node-login').classList.toggle('active', m === 'node');
      document.getElementById('admin-login-fields').classList.toggle('hidden', m !== 'admin');
      document.getElementById('node-login-fields').classList.toggle('hidden', m !== 'node');
    }

    const byId = id => document.getElementById(id);
    const normalizePorts = value => value.replace(/[‐‑‒–—―−﹘﹣－]/g, '-').trim();
    function preview(value, id) {
      const out = byId(id);
      out.className = 'preview';
      out.textContent = '';
      if (!value.trim()) return;
      const reserved = new Set(Object.keys(appData.gateway.reserved_ports).map(Number));
      const parts = normalizePorts(value).toLowerCase().split(',').map(v => v.trim());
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
    byId('rule-ports').addEventListener('paste', event => {
      const spec = normalizePorts(event.clipboardData.getData('text'));
      if (!spec.includes('-') && !spec.includes(',')) return;
      if (format !== 'list') {
        event.preventDefault();
        portMode('list');
        byId('rule-ports').value = spec;
        updatePortPreview();
      }
    });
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
      if (format === 'list') return normalizePorts(start.value);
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
      byId('install-text').textContent = '';
      for (const id of ['pool-list','key-list','node-owner','pool','nodes-tbody','rules-tbody']) byId(id).replaceChildren();
      byId('set-user').value = byId('set-pass').value = '';
      byId('rule-node').dataset.signature = byId('checker-node').dataset.signature = '';
      byId('rule-node').replaceChildren();
      byId('checker-node').replaceChildren();
      document.querySelectorAll('#app-view tbody').forEach(el=>el.replaceChildren());
      byId('poly-in').setAttribute('points','');
      byId('poly-out').setAttribute('points','');
      appData = null;
      scopedHistory.length = 0;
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
        byId('login-token').value = byId('login-pass').value = '';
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
      if (appData?.role === 'reseller' && !Object.keys(appData.nodes).length && tab !== 'nodes') {
        showMsg('Create a VPS allocation first.',true);
        return;
      }
      byId('page-title').textContent = byId('nav-'+tab).textContent;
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
      const manager = isAdmin || d.role === 'reseller';
      const accounts = Object.values(d.resellers || {});
      const account = d.resellers?.[d.reseller_id];
      byId('mode-picker').classList.toggle('hidden',!isAdmin);
      byId('reseller-control').classList.toggle('hidden',!isAdmin || gw.mode !== 'reseller');
      byId('node-owner-field').classList.toggle('hidden',!isAdmin || gw.mode !== 'reseller');
      byId('pool-help').textContent = account ? account.name + ' · Your pool ' + account.assigned_ports :
        gw.mode === 'reseller' ? 'Reserve a pool for each reseller, then allocate VPS ports inside it.' : 'Each VPS needs its own port range.';

      document.getElementById('nav-nodes').classList.toggle('hidden', !manager);
      document.getElementById('nav-settings').classList.toggle('hidden', !isAdmin);
      document.getElementById('rule-node-wrap').classList.toggle('hidden', !manager);
      document.getElementById('checker-node-wrap').classList.toggle('hidden', !manager);

      document.getElementById('ip-badge').textContent = 'Gateway  /  ' + gw.public_ip;
      const mBadge = document.getElementById('mode-badge');
      mBadge.textContent = gw.mode === 'reseller' ? 'Hosting Shared Reseller' : gw.mode === 'shared' ? 'Shared IPv4' : 'Dedicated IPv4';
      const eBadge = document.getElementById('engine-badge');
      eBadge.className = 'badge ' + (tr.frps_online ? 'badge-green' : 'badge-red');
      eBadge.innerHTML = '<span class="dot"></span>' + (tr.frps_online ? 'Tunnel online' : 'Tunnel offline');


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
      byId('node-create-card').classList.toggle('hidden',!manager || gw.mode === 'dedicated');
      if (account && !nodesArr.length && byId('panel-nodes').classList.contains('hidden')) switchTab('nodes');
      renderTestPagesTable(d);
      byId('assigned-summary').textContent = 'Rules follow current node assignments.';

      // Render Bandwidth Chart
      if (!isAdmin) {
        scopedHistory.push({in_bps:tr.in_bps, out_bps:tr.out_bps});
        if (scopedHistory.length > 60) scopedHistory.shift();
      }
      const hist = isAdmin ? (tr.history || []) : scopedHistory;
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
          const lDisp = (r.local_ip === '::1' ? '[::1]' : r.local_ip) + ':' + (r.mode !== 'single' ? 'same' : (r.local_port || r.ports));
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
        byId('btn-mode-reseller').className = 'btn btn-sm ' + (gw.mode === 'reseller' ? 'btn-green' : 'btn-outline');
        renderAccess(accounts,d);
      } else {
        byId('pool-list').replaceChildren();
        byId('key-list').replaceChildren();
        byId('node-owner').replaceChildren();
      }
      if (manager) renderNodesTable(d,now);
      else byId('nodes-tbody').replaceChildren();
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

    function showInstall(id) {
      const gw = appData.gateway;
      byId('install-text').textContent = `curl -sSL ${gw.install_url} | sudo bash -s -- node --server ${gw.public_ip} --token ${appData.nodes[id].token}`;
      byId('copy-install').textContent = 'Copy command';
      byId('install').showModal();
    }
    async function copyInstall(btn) {
      try {
        await navigator.clipboard.writeText(byId('install-text').textContent);
        btn.textContent = 'Copied';
      } catch {
        window.getSelection().selectAllChildren(byId('install-text'));
        btn.textContent = 'Selected · Copy manually';
      }
    }
    function selectPortMethod() {
      const auto = byId('allocation-kind').value === 'auto';
      byId('range-wrap').classList.toggle('hidden',auto);
      byId('new-node-ports').disabled = auto;
      byId('count-wrap').classList.toggle('hidden',!auto);
      byId('port-count').disabled = !auto;
      byId('new-preview').textContent = '';
    }
    function portTotal(spec) {
      return spec.split(',').reduce((count,part)=>{
        const [a,b] = part.split('-').map(Number);
        const lo = Math.max(1,a), hi = b || a;
        return count+hi-lo+1-Object.keys(appData.gateway.reserved_ports).filter(p=>p>=lo && p<=hi).length;
      },0);
    }
    function renderAccess(accounts,d) {
      const owner = byId('node-owner');
      const options = [['','Gateway ports'],...accounts.map(a=>[a.id,a.name+' · '+a.assigned_ports])];
      if (JSON.stringify(options)!==owner.dataset.options || !owner.options.length) {
        const prev = owner.value;
        owner.replaceChildren(...options.map(([id,name])=>new Option(name,id)));
        if (d.resellers?.[prev]) owner.value=prev;
        owner.dataset.options=JSON.stringify(options);
      }
      byId('pool-list').innerHTML = accounts.map(a=>{
        const children = Object.values(d.nodes).filter(n=>n.reseller_id===a.id);
        const free = portTotal(a.assigned_ports)-children.reduce((s,n)=>s+portTotal(n.assigned_ports),0);
        return `<div class="resource-row"><div><strong>${esc(a.name)}</strong> · <code>${esc(a.assigned_ports)}</code>
          <div class="hint">${children.length} VPS · ${free.toLocaleString()} free ports · ${esc(a.id)}</div></div>
          <div class="quick-actions"><button class="btn btn-outline btn-sm" onclick="editReseller('${a.id}')">Edit pool</button>
          <button class="btn btn-outline btn-sm" onclick="accessAction('resellers/rotate','${a.id}')">Rotate key</button>
          <button class="btn btn-crimson btn-sm" onclick="accessAction('resellers/delete','${a.id}')">Delete</button></div></div>`;
      }).join('') || '<p class="hint">No pools yet. Create one to give a hosting provider access.</p>';
      byId('key-list').innerHTML=(d.api_keys||[]).map(k=>`<div class="resource-row"><div><strong>${esc(k.name)}</strong><div class="hint">${esc(k.id)}</div></div><button class="btn btn-crimson btn-sm" onclick="accessAction('keys/delete','${k.id}')">Revoke</button></div>`).join('');
    }
    function editReseller(id='') {
      const account=appData.resellers?.[id];
      byId('reseller-edit').dataset.id=id;
      byId('rs-title').textContent=id?'Edit pool':'New reseller';
      byId('rs-name').value=account?.name||'';
      byId('rs-name').disabled=!!id;
      byId('rs-ports').value=account?.assigned_ports||'';
      preview(byId('rs-ports').value,'rs-preview');
      byId('reseller-edit').showModal();
    }
    const postAccess = (path,data)=>api('/api/'+path,{method:'POST',body:JSON.stringify(data)});
    function showKey(result) {
      byId('secret-title').textContent=result.reseller?'Reseller access key':'Admin API key';
      byId('secret-value').value=result.api_key;
      byId('copy-key').textContent='Copy key';
      byId('secret-dialog').showModal();
    }
    async function copyKey(btn) {
      const input=byId('secret-value');
      input.select();
      try { await navigator.clipboard.writeText(input.value); btn.textContent='Copied'; }
      catch { btn.textContent='Selected · Copy manually'; }
    }
    async function saveReseller(e) {
      e.preventDefault();
      const dialog=byId('reseller-edit'), id=dialog.dataset.id;
      try {
        const result=await postAccess(id?'resellers/assign':'resellers',{name:byId('rs-name').value,reseller_id:id,assigned_ports:normalizePorts(byId('rs-ports').value)});
        dialog.close();
        if(result.api_key) showKey(result);
        await refreshDashboard();
      } catch(err) { byId('rs-preview').className='preview invalid'; byId('rs-preview').textContent=err.message; }
    }
    async function createKey(e) {
      e.preventDefault();
      try {
        showKey(await postAccess('keys',{name:byId('key-name').value}));
        byId('key-name').value='';
        await refreshDashboard();
      } catch(err) { showMsg(err.message,true); }
    }
    async function accessAction(path,id) {
      const action=path==='keys/delete'?'Revoke admin API key':path==='resellers/rotate'?'Invalidate this reseller key and all its sessions, then issue a new key for':'Delete reseller';
      if(!confirm(action+' '+id+'?')) return;
      try {
        const result=await postAccess(path,path==='keys/delete'?{id}:{reseller_id:id});
        if(result.api_key) showKey(result);
        await refreshDashboard();
      } catch(err) { showMsg(err.message,true); }
    }
    function renderPool(nodes, gw) {
      const palette = ['#54e2c5','#b1a2ff','#78c4ff','#ffba78','#e08eba'];
      const segments = [], keys = [];
      const account = appData.resellers?.[appData.reseller_id];
      let available = account ? portTotal(account.assigned_ports) : 65535 - Object.keys(gw.reserved_ports).length;
      nodes.forEach((node,i) => {
        const color = palette[i % palette.length];
        for (const part of node.assigned_ports.split(',')) {
          const [first,last] = part.split('-').map(Number);
          const lo = Math.max(1,first), hi = last || first;
          const count = hi-lo+1;
          if (!(count > 0)) continue;
          available -= count - Object.keys(gw.reserved_ports).filter(p => p>=lo && p<=hi).length;
          segments.push(`<span style="background:${color};left:${100*(lo-1)/65535}%;width:${100*count/65535}%"></span>`);
        }
        keys.push(`<span><i style="background:${color}"></i>${esc(node.name)} · ${esc(node.assigned_ports)}</span>`);
      });
      byId('pool').innerHTML = `<strong>${available.toLocaleString()} unassigned ports</strong><div class="port-track" aria-hidden="true">${segments.join('')}</div><div class="port-key">${keys.join('')}</div>`;
    }
    function renderNodesTable(d, now) {
      const topLevel = d.reseller_id ? Object.values(d.nodes) :
        [...Object.values(d.nodes).filter(n=>!n.reseller_id), ...Object.values(d.resellers||{})];
      renderPool(topLevel, d.gateway);
      const tbody = document.getElementById('nodes-tbody');
      const nodesArr = Object.values(d.nodes || {});
      tbody.innerHTML = nodesArr.map(n => {
        const online = (now - (n.last_seen || 0)) < 25;
        const nt = (d.node_traffic && d.node_traffic[n.id]) || { traffic_in: 0, traffic_out: 0, in_bps: 0, out_bps: 0 };
        return `<tr>
          <td><strong>${esc(n.name)}</strong><br>${esc(d.resellers?.[n.reseller_id]?.name || '')}<div class="mono" style="font-size:0.75rem;color:var(--muted);">ID: ${esc(n.id)}</div></td>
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
          <td>
            <div class="quick-actions">
              <button class="btn btn-outline btn-sm" onclick="showInstall('${esc(n.id)}')">Connect</button>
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
        showMsg('Gateway switched to ' + (mode === 'reseller' ? 'Hosting Shared Reseller' : mode === 'shared' ? 'Shared IPv4' : 'Dedicated IPv4') + ' mode!', false);
        await refreshDashboard();
      } catch (err) { showMsg(err.message, true); }
    }

    async function createNode(e) {
      e.preventDefault();
      try {
        const body = {
          name: document.getElementById('new-node-name').value || 'Shared-Node',
          assigned_ports: normalizePorts(byId('new-node-ports').value),
          auto_forward: document.getElementById('new-node-auto').value === 'true'
        };
        if (byId('allocation-kind').value === 'auto') {
          delete body.assigned_ports;
          body.port_count = byId('port-count').valueAsNumber;
        }
        if (appData.role === 'admin' && byId('node-owner').value) body.reseller_id = byId('node-owner').value;
        const created = await api('/api/nodes', { method: 'POST', body: JSON.stringify(body) });
        document.getElementById('new-node-name').value = '';
        document.getElementById('new-node-ports').value = '';
        byId('new-preview').textContent = '';
        showMsg('VPS assigned ' + created.public_ip + ' · ' + created.node.assigned_ports + '. Select Connect for the installer.',false);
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
      const body = {node_id:dialog.dataset.node, assigned_ports:normalizePorts(byId('allocation-spec').value)};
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
        tbody.innerHTML = '<tr><td colspan="5" style="text-align:center;color:var(--muted);">Test pages are off. Choose a free assigned port to start one.</td></tr>';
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
        showMsg('Stop requested. The node will release its test listeners on the next sync.', false);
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
    if mode not in ("shared", "dedicated", "reseller"):
        raise ValueError("Choose dedicated, shared or reseller.")
    if mode != "reseller" and state["resellers"]:
        raise ValueError("Remove reseller pools before leaving reseller mode.")
    if mode == "dedicated" and len(state["nodes"]) > 1:
        raise ValueError("Dedicated mode requires a single node. Remove extra nodes first.")
    # Keep existing limits across mode switches, including custom dedicated ranges.
    state["gateway"]["mode"] = mode


def op_ssh(state, nid, public, local, local_ip=None):
    if nid not in state["nodes"]:
        raise ValueError("Unknown node.")
    for port in (public, local):
        if type(port) is not int or not 1 <= port <= 65535 or port in RESERVED_PORTS:
            raise ValueError("Choose an unreserved SSH port from 1 to 65535.")
    node = state["nodes"][nid]
    validate_assignment(node, [(public, public)])
    if local_ip is None:
        local_ip = next((r.get("local_ip") for r in state["rules"]
                         if r.get("service") == "ssh" and r["node_id"] == nid), "127.0.0.1")
    if local_ip not in ("127.0.0.1", "::1"):
        raise ValueError("SSH must target a loopback address.")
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
    rule, _ = op_add_rule(state, nid, "SSH", "tcp", str(public), local_ip=local_ip, local_port=local)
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
    local_ip = (local_ip or "127.0.0.1").strip()
    if not re.fullmatch(r"[a-fA-F0-9:.]+",local_ip):
        raise ValueError("Enter a valid local IP address.")
    local_ip = str(ipaddress.ip_address(local_ip))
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


def public_record(item):
    return {k: v for k, v in item.items() if k != "digest"}


def issue_key(item):
    key = item["id"] + "." + secrets.token_urlsafe(32)
    item["digest"] = hashlib.sha256(key.encode()).hexdigest()
    return key


def access_session(state, token):
    if not isinstance(token, str) or not token.isascii():
        return None
    key_id = token.partition(".")[0]
    item = state["api_keys"].get(key_id) or state["resellers"].get(key_id)
    if not item or not hmac.compare_digest(item["digest"], hashlib.sha256(token.encode()).hexdigest()):
        return None
    role = "reseller" if key_id in state["resellers"] else "admin"
    return {"role":role, "key_id":key_id, "digest":item["digest"]}


def session_valid(state, sess):
    if sess["role"] == "node":
        return sess.get("node_id") in state["nodes"]
    if "key_id" not in sess:
        return sess["role"] == "admin"
    reseller = sess["role"] == "reseller"
    item = state["resellers" if reseller else "api_keys"].get(sess["key_id"])
    return bool(item and item["digest"] == sess["digest"] and
                (not reseller or state["gateway"]["mode"] == "reseller"))


def format_ranges(ranges):
    return "0-65535" if ranges == [(1, 65535)] else ",".join(
        f"{lo}-{hi}" if lo != hi else str(lo) for lo, hi in ranges)


def reseller_operation(state, action, body):
    if state["gateway"]["mode"] != "reseller":
        raise ValueError("Select Hosting Shared Reseller mode first.")
    accounts = state["resellers"]
    creating = action == "create"
    rid = "rs_" + secrets.token_hex(10) if creating else body.get("reseller_id")
    if creating:
        name = (body.get("name") or "").strip()[:48]
        if not name:
            raise ValueError("A reseller name is required.")
        item = {"id":rid, "name":name}
    else:
        if rid not in accounts:
            raise ValueError("Unknown reseller.")
        item = accounts[rid]
    children = [n for n in state["nodes"].values() if n.get("reseller_id") == rid]
    if action == "delete":
        if children:
            raise ValueError("Delete this reseller's VPS allocations first.")
        del accounts[rid]
        return {"ok":True}
    if action in ("create","assign"):
        ranges, _, _ = parse_port_ranges(body.get("assigned_ports"))
        candidate = {"name":item["name"],"assigned_ports":format_ranges(ranges)}
        for other in accounts.values():
            if other["id"] != rid and ranges_overlap(ranges, parse_port_ranges(other["assigned_ports"])[0]):
                raise ValueError(f"Pool overlaps {other['name']}. Choose a free range.")
        for node in state["nodes"].values():
            current = parse_port_ranges(node["assigned_ports"])[0]
            if node.get("reseller_id") == rid:
                validate_assignment(candidate, current)
            elif not node.get("reseller_id") and ranges_overlap(ranges,current):
                raise ValueError(f"Pool overlaps {node['name']}. Narrow its assignment first.")
        item["assigned_ports"] = candidate["assigned_ports"]
        accounts[rid] = item
    result = {"ok":True, "reseller":public_record(item)}
    if action in ("create","rotate"):
        result["api_key"] = issue_key(item)
    return result


def available_ports(state, owner=None):
    allowed = parse_port_ranges(state["resellers"][owner]["assigned_ports"])[0] if owner else [(1,65535)]
    free = {p for lo,hi in allowed for p in range(lo,hi+1)} - RESERVED_PORTS.keys()
    used = [n for n in state["nodes"].values() if n.get("reseller_id") == owner]
    if not owner:
        used.extend(state["resellers"].values())
    for item in used:
        for lo,hi in parse_port_ranges(item["assigned_ports"])[0]:
            free.difference_update(range(lo,hi+1))
    return free


def allocate_block(state, owner, count):
    if type(count) is not int or not 1 <= count <= 65535:
        raise ValueError("port_count must be a positive integer up to 65535.")
    free = available_ports(state, owner)
    start = 1
    for port in range(1,65536):
        if port not in free:
            start = port + 1
        elif port-start+1 == count:
            return format_ranges([(start,port)])
    raise ValueError("No contiguous block of that size is free.")


def checked_assignment(state, node_id, spec, owner=None):
    ranges, _, _ = parse_port_ranges(spec)
    if owner:
        if state["gateway"]["mode"] != "reseller" or owner not in state["resellers"]:
            raise ValueError("Unknown reseller pool.")
        validate_assignment(state["resellers"][owner], ranges)
    else:
        for account in state["resellers"].values():
            if ranges_overlap(ranges,parse_port_ranges(account["assigned_ports"])[0]):
                raise ValueError(f"Ports reserved for {account['name']}.")
    for other_id, other in state["nodes"].items():
        if other_id == node_id:
            continue
        other_ranges, _, _ = parse_port_ranges(other["assigned_ports"], False)
        overlap = ranges_overlap(ranges, other_ranges)
        if overlap:
            raise ValueError(f"Port {overlap[0]} belongs to {other['name']} ({other_id}). Narrow that assignment first.")
    return format_ranges(ranges)


def op_create_node(state, name, assigned_ports, auto_forward=True, owner=None):
    clean_name = (name or "Node").strip()[:48]
    slug = re.sub(r"[^a-z0-9]+", "-", clean_name.lower()).strip("-") or "node"
    node_id = f"{slug}-{secrets.token_hex(8)}"

    if state["gateway"]["mode"] == "dedicated" and state["nodes"]:
        raise ValueError("Switch to Shared IPv4 and limit the primary assignment before adding nodes.")

    norm_spec = checked_assignment(state, node_id, assigned_ports, owner)
    node = {
        "reseller_id": owner,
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
    node = state["nodes"][node_id]
    norm_spec = checked_assignment(state, node_id, assigned_ports, node.get("reseller_id"))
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
    occupied = {int(p["port"]) for p in node.get("listening_ports", [])}
    mapped = {p["remotePort"] for p in build_desired_proxies_for_node(state, node)
              if p["localPort"] != p["remotePort"] or p["localIP"] != "127.0.0.1"}
    added = []
    for s, e in ranges:
        for p in range(s, e + 1):
            if p not in INTERNAL_SKIP_PORTS:
                if p in mapped or (p in occupied and p not in cur):
                    raise ValueError(f"Port {p} is already in use. Choose a free assigned port.")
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
        if length > 512 * 1024:
            raise ValueError("Request too large")
        raw = self.rfile.read(length)
        return json.loads(raw.decode("utf-8"))

    def _get_session(self):
        authorization = self.headers.get("Authorization")
        if authorization is not None:
            scheme, _, key = authorization.partition(" ")
            return access_session(load_state(), key.strip()) if scheme.lower() == "bearer" else None
        # Allow local CLI internal key bypass from 127.0.0.1
        ikey = self.headers.get("X-Vampire-Internal")
        if ikey and self.client_address[0] in ("127.0.0.1", "::1"):
            if hmac.compare_digest(ikey, ensure_internal_key()):
                return {"role": "admin", "node_id": None}

        # Allow Node CLI authentication via X-Vampire-Token header
        ntok = self.headers.get("X-Vampire-Token")
        if ntok is not None:
            st = load_state()
            node = find_node_by_token(st, ntok.strip())
            if node:
                return {"role": "node", "node_id": node["id"]}

            return None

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

        if path in ("/api/overview", "/api/nodes", "/api/rules", "/api/resellers", "/api/keys"):
            sess = self._get_session()
            if not sess:
                return self._send_json({"error": "Authentication required"}, 401)
            state = load_state()
            if not session_valid(state, sess):
                return self._send_json({"error":"Access revoked"}, 401)
            gw = state["gateway"]
            role = sess["role"]
            scoped_node = sess.get("node_id")

            with TRAFFIC_LOCK:
                tr_copy = dict(GLOBAL_TRAFFIC)
                tr_copy["history"] = list(GLOBAL_TRAFFIC["history"])
                all_proxies = list(PROXY_TRAFFIC.values())
                nt_copy = dict(NODE_TRAFFIC)

            owner = sess.get("key_id") if role == "reseller" else None
            nodes_out = {k:n for k,n in state["nodes"].items() if role == "admin" or
                         (owner and n.get("reseller_id") == owner) or k == scoped_node}
            rules_out = [r for r in state["rules"] if r["node_id"] in nodes_out]
            proxies_out = sorted((p for p in all_proxies if p.get("node_id") in nodes_out),
                                 key=lambda p:(p["port"],p["proto"]))
            nt_copy = {k:v for k,v in nt_copy.items() if k in nodes_out}
            if role != "admin":
                tr_copy = {"frps_online":tr_copy.get("frps_online"), "history":[]}
                for field,source in (("total_in","traffic_in"),("total_out","traffic_out"),
                                     ("in_bps","in_bps"),("out_bps","out_bps"),
                                     ("active_conns","conns"),("online_proxies","online_proxies")):
                    tr_copy[field] = sum(n.get(source,0) for n in nt_copy.values())
            pools = {k:public_record(v) for k,v in state["resellers"].items() if role == "admin" or k == owner}
            keys = [public_record(v) for v in state["api_keys"].values()] if role == "admin" else []
            if path != "/api/overview":
                if path in ("/api/resellers","/api/keys") and role != "admin":
                    return self._send_json({"error":"Admin only"},403)
                field = path.rsplit("/",1)[1]
                return self._send_json({field:{"nodes":nodes_out,"rules":rules_out,"resellers":pools,"keys":keys}[field]})
            return self._send_json({
                "role": role,
                "reseller_id":owner,
                "resellers":pools,
                "api_keys":keys,
                "gateway": {
                    "public_ip": gw.get("public_ip"),
                    "mode": gw.get("mode", "dedicated"),
                    "bind_port": gw.get("bind_port", 20000),
                    "dashboard_port": gw.get("dashboard_port", 7500),
                    "admin_user": gw.get("admin_user", "admin") if role == "admin" else None,
                    "install_url": gw.get("install_url", "https://iproute.vampirenodes.in"),
                    "reserved_ports": RESERVED_PORTS,
                    "ssh_ipv6": True,
                },
                "nodes": nodes_out,
                "rules": rules_out,
                "proxies": proxies_out,
                "node_traffic": nt_copy,
                "traffic": tr_copy,
            })

        return self._send_json({"error": "Not found"}, 404)

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)

        try:
            body = self._read_json()
            if not isinstance(body, dict):
                raise ValueError("Expected an object")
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
                if not node or (node.get("reseller_id") and content.get("user") != node["id"]):
                    return self._send_json({"reject": True, "reject_reason": "Invalid or revoked Vampire Node Token"})
                return self._send_json({"reject": False, "unchange": True})

            if op == "NewProxy":
                user_info = content.get("user") or {}
                metas = user_info.get("metas") or {}
                ntoken = metas.get("node_token") or ""
                node = find_node_by_token(state, ntoken)
                if not node:
                    return self._send_json({"reject": True, "reject_reason": "Unauthorized node"})

                if node.get("reseller_id") and (user_info.get("user") != node["id"] or
                        content.get("proxy_type") not in ("tcp","udp") or
                        not str(content.get("proxy_name","")).startswith(node["id"]+".")):
                    return self._send_json({"reject":True,"reject_reason":"Invalid node identity or protocol"})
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
                    return self._send_json({"error": "Invalid or revoked Node Token", "revoked":True}, 403)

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
                    "test_pages": node.get("test_pages", []),
                    "proxies": desired,
                })

        # ------------------------------------------------------------------
        # 3. Dashboard Login / Logout
        # ------------------------------------------------------------------
        if path == "/api/login":
            state = load_state()
            gw = state["gateway"]
            if any(k in body and not isinstance(body[k],str) for k in ("username","password","token")):
                return self._send_json({"error":"Invalid credentials"},400)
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
                account = access_session(state, ntok)
                if account and account["role"] == "reseller" and session_valid(state, account):
                    sid = secrets.token_hex(24)
                    SESSIONS[sid] = dict(account, exp=time.time()+86400)
                    cookie = f"vampire_sid={sid}; Path=/; HttpOnly; SameSite=Lax; Max-Age=86400"
                    return self._send_json({"ok":True,"role":"reseller"},200,set_cookie=cookie)
                node = find_node_by_token(state, ntok)
                if node:
                    sid = secrets.token_hex(24)
                    SESSIONS[sid] = {"role": "node", "node_id": node["id"], "exp": time.time() + 86400 * 7}
                    cookie = f"vampire_sid={sid}; Path=/; HttpOnly; SameSite=Lax; Max-Age=604800"
                    return self._send_json({"ok": True, "role": "node", "node_id": node["id"]}, 200, set_cookie=cookie)
                return self._send_json({"error": "Invalid Node Token"}, 401)

        if path == "/api/logout":
            cookies = http.cookies.SimpleCookie(self.headers.get("Cookie",""))
            if "vampire_sid" in cookies:
                SESSIONS.pop(cookies["vampire_sid"].value, None)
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

                if not session_valid(state, sess):
                    return self._send_json({"error":"Access revoked"},401)
                for field in ("node_id","reseller_id","id","name","local_ip","proto","mode","assigned_ports"):
                    if body.get(field) is not None and not isinstance(body[field],str):
                        raise ValueError(f"{field} must be a string.")
                if len(body.get("assigned_ports") or "") > 4096:
                    raise ValueError("Port assignments must be at most 4096 characters.")
                if "auto_forward" in body and type(body["auto_forward"]) is not bool:
                    raise ValueError("auto_forward must be a boolean.")
                owner = sess.get("key_id") if role == "reseller" else None
                if owner:
                    if body.get("reseller_id") not in (None, owner):
                        return self._send_json({"error":"Forbidden"},403)
                    if path != "/api/nodes":
                        scoped_node = body.get("node_id")
                        if path in ("/api/rules/toggle","/api/rules/delete") and body.get("id"):
                            scoped_node = next((r["node_id"] for r in state["rules"] if r["id"] == body["id"]), None)
                        if state["nodes"].get(scoped_node,{}).get("reseller_id") != owner:
                            return self._send_json({"error":"Select one of your VPS nodes."},403)
                if (role == "admin" and sess.get("key_id") and not body.get("node_id") and
                        path in ("/api/rules","/api/ssh","/api/test-pages/add","/api/test-pages/remove","/api/ports/check","/api/rules/delete")
                        and not (path == "/api/rules/delete" and body.get("id"))):
                    raise ValueError("Specify node_id for this action.")
                if path == "/api/ssh":
                    nid = body.get("node_id") if role == "admin" else scoped_node
                    rule = op_ssh(state, nid, body.get("public"), body.get("local"), body.get("local_ip"))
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
                        "message": f"Requested test pages on port(s) {', '.join(map(str, added))}! Open {sample_url} in ~2 seconds.",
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

                if role not in ("admin","reseller"):
                    return self._send_json({"error":"Hosting privileges required"},403)
                if path == "/api/nodes":
                    owner = owner or body.get("reseller_id") or None
                    if owner and owner not in state["resellers"]:
                        raise ValueError("Unknown reseller.")
                    if "port_count" in body:
                        if body.get("assigned_ports"):
                            raise ValueError("Supply assigned_ports or port_count, not both.")
                        body["assigned_ports"] = allocate_block(state, owner, body["port_count"])
                    node = op_create_node(
                        state,
                        owner=owner,
                        name=body.get("name"),
                        assigned_ports=body.get("assigned_ports"),
                        auto_forward=body.get("auto_forward", True),
                    )
                    save_state(state)
                    gw = state["gateway"]
                    install = (f"curl -fsSL {gw['install_url']} | sudo bash -s -- node "
                               f"--server {gw['public_ip']} --token {node['token']}")
                    return self._send_json({"ok": True, "node": node, "public_ip":gw["public_ip"], "install_command":install})

                if path == "/api/nodes/assign":
                    nid = body.get("node_id")
                    norm = op_assign_node_ports(state, nid, body.get("assigned_ports"))
                    save_state(state)
                    return self._send_json({"ok": True, "assigned_ports": norm})

                if path == "/api/nodes/auto":
                    nid = body.get("node_id")
                    if nid not in state["nodes"]:
                        return self._send_json({"error": "Node not found"}, 404)
                    if "auto_forward" not in body:
                        raise ValueError("Specify auto_forward.")
                    state["nodes"][nid]["auto_forward"] = body["auto_forward"]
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

                if role != "admin":
                    return self._send_json({"error":"Admin only"},403)
                if path in ("/api/resellers","/api/resellers/assign","/api/resellers/rotate","/api/resellers/delete"):
                    action = "create" if path == "/api/resellers" else path.rsplit("/",1)[1]
                    result = reseller_operation(state, action, body)
                    save_state(state)
                    return self._send_json(result)
                if sess.get("key_id"):
                    return self._send_json({"error":"Use an admin login to manage keys or gateway settings."},403)
                if path == "/api/keys":
                    name = (body.get("name") or "").strip()[:48]
                    if not name:
                        raise ValueError("Give this key a name.")
                    item = {"id":"ak_"+secrets.token_hex(10),"name":name}
                    key = issue_key(item)
                    state["api_keys"][item["id"]] = item
                    save_state(state)
                    return self._send_json({"ok":True, "key":public_record(item), "api_key":key})
                if path == "/api/keys/delete":
                    if not state["api_keys"].pop(body.get("id"),None):
                        raise ValueError("No such key.")
                    save_state(state)
                    return self._send_json({"ok":True})
                if path == "/api/gateway/mode":
                    set_mode(state,body.get("mode"))
                    save_state(state)
                    return self._send_json({"ok":True,"mode":body["mode"]})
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

        except (ValueError, TypeError) as ve:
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
        mode = args[2]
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

    if cmd == "api-key":
        result = internal_api_call("POST","/api/keys",{"name":args[1] if len(args)>1 else "Hosting panel"})
        print("Admin provisioning key (shown once):",result["api_key"])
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
            if nid == "primary":
                raise ValueError("Primary node cannot be deleted.")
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
        except (ValueError, urllib.error.URLError) as err:
            sys.exit(str(err))
    run_server()
VAMPIRE_DASH_PY_EOF
  chmod +x "$VAMPIRE_DIR/dashboard/vampire_dashboard.py"
}

emit_node_agent() {
  cat << 'VAMPIRE_AGENT_PY_EOF'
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
VAMPIRE_AGENT_PY_EOF
}

deploy_node_agent() {
  mkdir -p "$VAMPIRE_DIR"
  emit_node_agent > "$VAMPIRE_DIR/vampire_node_agent.py"
  chmod +x "$VAMPIRE_DIR/vampire_node_agent.py"
}

# ==============================================================================
# WATCHDOG (AUTO SELF-HEAL)
# ==============================================================================
setup_watchdog() {
  log_step "Installing Vampire auto-heal watchdog..."
  mkdir -p "$VAMPIRE_DIR"

  cat > "$VAMPIRE_DIR/watchdog.sh" << 'WATCHDOG'
#!/bin/bash
trap 'exit 0' TERM INT
VAMPIRE_DIR="/etc/vampire"
LOG_FILE="$VAMPIRE_DIR/watchdog.log"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE"; }

rotate_log() {
  if [ -f "$LOG_FILE" ] && [ "$(wc -l < "$LOG_FILE")" -gt 1000 ]; then
    tail -n 500 "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
  fi
}

while true; do
  rotate_log
  for svc in vampire-dashboard vampire-gateway vampire-node vampire-agent wg-quick@wg0 vampire-app; do
    if systemctl is-enabled --quiet "$svc" 2>/dev/null; then
      if ! systemctl is-active --quiet "$svc"; then
        log "ALERT: $svc is DOWN. Restarting..."
        systemctl restart --no-block "$svc" && log "RECOVERED: $svc restart triggered." || log "FAILED: could not restart $svc"
      fi
    fi
  done
  sleep 15 &
  wait $! || true
done
WATCHDOG

  chmod +x "$VAMPIRE_DIR/watchdog.sh"

  cat > /etc/systemd/system/vampire-watchdog.service << EOF
[Unit]
Description=Vampire Hosting -- Auto Self-Heal Watchdog
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=/bin/bash $VAMPIRE_DIR/watchdog.sh
Restart=always
RestartSec=5s
TimeoutStopSec=2s
KillMode=mixed

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now vampire-watchdog >/dev/null 2>&1
  log_info "Watchdog active -- auto self-healing services 24/7!"
}

# ==============================================================================
# 24/7 AUTO-CONFIG & SSH DISCONNECT SHIELD
# ==============================================================================
apply_247_optimizations() {
  log_step "Enabling user lingering so SSH logout never kills processes..."
  mkdir -p /var/lib/systemd/linger 2>/dev/null || true
  touch /var/lib/systemd/linger/root 2>/dev/null || true
  loginctl enable-linger root 2>/dev/null || true
  if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    touch "/var/lib/systemd/linger/${SUDO_USER}" 2>/dev/null || true
    loginctl enable-linger "$SUDO_USER" 2>/dev/null || true
    log_info "Linger enabled for user: ${BOLD}$SUDO_USER${NC} and root"
  else
    log_info "Linger enabled for root"
  fi

  log_step "Configuring systemd-logind to protect background processes on logout..."
  mkdir -p /etc/systemd/logind.conf.d 2>/dev/null || true
  cat > /etc/systemd/logind.conf.d/99-vampire-247.conf << 'EOF'
[Login]
KillUserProcesses=no
KillExcludeUsers=root
EOF
  systemctl reload systemd-logind >/dev/null 2>&1 || true
  log_info "systemd-logind configured: KillUserProcesses=no"

  log_step "Tuning TCP keepalive so tunnels never drop on idle..."
  mkdir -p /etc/sysctl.d 2>/dev/null || true
  cat > /etc/sysctl.d/99-vampire-keepalive.conf << 'EOF'
net.ipv4.tcp_keepalive_time = 60
net.ipv4.tcp_keepalive_intvl = 10
net.ipv4.tcp_keepalive_probes = 6
EOF
  sysctl -p /etc/sysctl.d/99-vampire-keepalive.conf >/dev/null 2>&1 || true
  log_info "TCP keepalive active (60s probe cycle)"
}

setup_app_247() {
  local app_name="${1:-}" app_cmd="${2:-}" app_dir="${3:-}"

  banner
  echo -e "${BOLD}${GREEN}=== VAMPIRE 24/7 APP / GAME DAEMONIZER ===${NC}"
  echo -e "${YELLOW}  Convert any game server, website, or bot into a 24/7 auto-restarting service.${NC}\n"

  if [ -z "$app_name" ]; then
    tty_read "  Enter service name (e.g. minecraft, myweb, bot): " app_name
  fi
  app_name=$(echo "$app_name" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')
  [ -z "$app_name" ] && app_name="vampire-app"

  if [ -z "$app_cmd" ]; then
    tty_read "  Enter full start command (e.g. java -Xmx4G -jar server.jar nogui): " app_cmd
  fi
  [ -z "$app_cmd" ] && { log_error "Command cannot be empty."; exit 1; }

  if [ -z "$app_dir" ]; then
    tty_read "  Enter working directory [Default: $(pwd)]: " app_dir
    app_dir="${app_dir:-$(pwd)}"
  fi

  log_step "Creating 24/7 systemd service for: $app_name ..."

  cat > "/etc/systemd/system/${app_name}.service" << EOF
[Unit]
Description=Vampire 24/7 Service -- $app_name
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=$app_dir
ExecStart=$app_cmd
Restart=always
RestartSec=5s
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now "${app_name}.service" >/dev/null 2>&1
  systemctl restart "${app_name}.service"

  sleep 1
  if systemctl is-active --quiet "${app_name}.service"; then
    log_info "Service ${BOLD}$app_name${NC} is now running 24/7 in the background!"
    echo ""
    echo -e "  Manage your service:"
    echo -e "    Status:   ${CYAN}systemctl status $app_name${NC}"
    echo -e "    Logs:     ${CYAN}journalctl -u $app_name -f${NC}"
    echo -e "    Restart:  ${CYAN}systemctl restart $app_name${NC}"
    echo -e "    Stop:     ${CYAN}systemctl stop $app_name${NC}"
    echo ""
  else
    log_warn "Service started but may have exited. Check: journalctl -u $app_name -n 30"
  fi
}

setup_247() {
  local subcmd="${1:-}"
  install_vampire_cmd >/dev/null 2>&1 || true

  if [ "$subcmd" = "app" ] || [ "$subcmd" = "service" ]; then
    shift || true
    setup_app_247 "$@"
    return
  fi

  if [ "$subcmd" = "run" ]; then
    shift || true
    local run_cmd="$*"
    setup_app_247 "vampire-app" "$run_cmd" "$(pwd)"
    return
  fi

  if [ -n "$subcmd" ] && [ "$subcmd" != "all" ]; then
    local run_cmd="$subcmd"
    if [ $# -gt 0 ]; then
      run_cmd="$run_cmd $*"
    fi
    setup_app_247 "vampire-app" "$run_cmd" "$(pwd)"
    return
  fi

  banner
  echo -e "${BOLD}${GREEN}=== VAMPIRE 24/7 AUTO-CONFIG & DISCONNECT SHIELD ===${NC}"
  echo -e "${YELLOW}  Locking system so services NEVER stop when SSH closes or VPS reboots.${NC}\n"

  apply_247_optimizations
  log_step "Verifying auto-healing watchdog & systemd services..."
  setup_watchdog

  local any_found=false
  for svc in vampire-dashboard vampire-gateway vampire-node vampire-agent wg-quick@wg0 vampire-app; do
    if [ -f "/etc/systemd/system/${svc}.service" ] || [ -f "/lib/systemd/system/${svc}.service" ] || systemctl is-enabled --quiet "$svc" 2>/dev/null; then
      systemctl daemon-reload >/dev/null 2>&1 || true
      systemctl enable --now "$svc" >/dev/null 2>&1 || true
      systemctl restart "$svc" >/dev/null 2>&1 || true
      log_info "Service active & enabled on boot: ${BOLD}$svc${NC}"
      any_found=true
    fi
  done

  if ! $any_found; then
    log_warn "No active routing tunnel service found yet."
    echo -e "  To set up routing: ${CYAN}sudo vampire gateway${NC} (Gateway) or ${CYAN}sudo vampire node ...${NC} (Node)"
  fi

  echo ""
  echo -e "${GREEN}${BOLD}[OK] 24/7 AUTO-CONFIG COMPLETE!${NC}"
  echo -e "${CYAN}================================================================================${NC}\n"
}

# ==============================================================================
# GATEWAY SETUP (CUSTOM DASHBOARD LOGIN + DEDICATED / SHARED IPv4 CHOICE)
# ==============================================================================
setup_gateway() {
  local dash_user="" dash_pass="" ipv4_mode="" shared_ports=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --user|-u)         dash_user="$2";    shift 2 ;;
      --pass|-p)         dash_pass="$2";    shift 2 ;;
      --mode|-m)         ipv4_mode="$2";    shift 2 ;;
      --shared-ports)    shared_ports="$2"; shift 2 ;;
      *) shift ;;
    esac
  done

  banner
  echo -e "${BOLD}${GREEN}=== SETTING UP VAMPIRE GATEWAY & CUSTOM PORT DASHBOARD (:7500) ===${NC}"
  print_reserved_warning
  echo ""

  install_dependencies
  download_engine "frps"
  install_vampire_cmd
  deploy_dashboard_files

  PUBLIC_IP=$(detect_public_ip)
  log_info "Detected Gateway Public IPv4: ${BOLD}$PUBLIC_IP${NC}"
  echo ""

  # 1. Interactive Custom Username & Password for Vampire Dashboard (:7500)
  echo -e "${CYAN}${BOLD}--- Step 1: Choose Custom Vampire Dashboard Login (Port 7500) ---${NC}"
  if [ -z "$dash_user" ]; then
    tty_read "  Enter Dashboard Username [default: admin]: " dash_user
    dash_user="${dash_user:-admin}"
  fi
  if [ -z "$dash_pass" ]; then
    tty_read "  Enter Dashboard Password (press Enter to auto-generate): " dash_pass true
    if [ -z "$dash_pass" ]; then
      dash_pass="Vamp@$(openssl rand -hex 4)"
      echo -e "  Generated Dashboard Password: ${YELLOW}${BOLD}$dash_pass${NC}"
    fi
  fi

  # 2. Interactive Choice: Dedicated IPv4 vs Shared IPv4
  echo ""
  echo -e "${CYAN}${BOLD}--- Step 2: Select Gateway IPv4 Routing Mode ---${NC}"
  echo -e "  ${BOLD}[1] Dedicated IPv4${NC} — 1 Node gets full IPv4 & 0-Max (0-65535) TCP/UDP port forwarding"
  echo -e "  ${BOLD}[2] Shared IPv4${NC}    — Share this IPv4 across multiple Nodes; Admin assigns ports via terminal/dashboard"
  echo -e "  ${BOLD}[3] Hosting Shared Reseller${NC} — Delegate port pools to hosting providers for their VPSs"
  if [ -z "$ipv4_mode" ]; then
    local mode_choice=""
    tty_read "  Select Mode [1 = Dedicated IPv4, 2 = Shared IPv4, 3 = Hosting Shared Reseller | default: 1]: " mode_choice
    if [[ "$mode_choice" == 3 || "${mode_choice,,}" == reseller ]]; then
      ipv4_mode="reseller"
    elif [ "$mode_choice" = "2" ] || [ "${mode_choice,,}" = "shared" ]; then
      ipv4_mode="shared"
    else
      ipv4_mode="dedicated"
    fi
  fi

  if [[ "$ipv4_mode" == "3" ]]; then ipv4_mode=reseller; fi
  if [[ "$ipv4_mode" == "shared" || "$ipv4_mode" == "reseller" ]] && [ -z "$shared_ports" ]; then
    tty_read "  Initial ports to assign to Primary Node [default: 8080,25565,30000-30050]: " shared_ports
    shared_ports="${shared_ports:-8080,25565,30000-30050}"
  fi

  log_step "Initializing Vampire Dashboard state (${ipv4_mode^^} IPv4)..."
  local init_json
  init_json=$(python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli init-gateway \
    "$PUBLIC_IP" "$ipv4_mode" "$dash_user" "$dash_pass" "$shared_ports")

  local frp_master_token frp_internal_pass primary_token primary_ports
  frp_master_token=$(echo "$init_json" | jq -r '.frp_master_token')
  frp_internal_pass=$(echo "$init_json" | jq -r '.frp_internal_pass')
  primary_token=$(echo "$init_json" | jq -r '.primary_token')
  primary_ports=$(echo "$init_json" | jq -r '.primary_ports')

  # 3. Start Custom Vampire Dashboard Service on Port 7500 FIRST (serves UI + FRP plugin guard)
  cat > /etc/systemd/system/vampire-dashboard.service << SVCEOF
[Unit]
Description=Vampire Custom Port Management & Traffic Dashboard (Port 7500)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Environment=VAMPIRE_DIR=$VAMPIRE_DIR
Environment=VAMPIRE_DASHBOARD_PORT=$DASHBOARD_PORT
ExecStart=/usr/bin/python3 $VAMPIRE_DIR/dashboard/vampire_dashboard.py
Restart=always
RestartSec=2s
TimeoutStopSec=2s
KillMode=mixed
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
SVCEOF

  systemctl daemon-reload
  systemctl enable --now vampire-dashboard >/dev/null 2>&1
  systemctl restart vampire-dashboard
  sleep 1

  # 4. Configure Internal Tunnel Engine on Port 20000 (NO stock FRP UI on 7500!)
  cat > "$VAMPIRE_DIR/frps.toml" << TOMLEOF
# Vampire Gateway Tunnel Engine (Port 20000)
# Managed by Custom Vampire Dashboard on Port 7500
bindPort = $DEFAULT_BIND_PORT
auth.method = "token"
auth.token = "$frp_master_token"
maxPortsPerClient = 0

[webServer]
addr = "127.0.0.1"
port = $FRP_INTERNAL_PORT
user = "vampire_internal"
password = "$frp_internal_pass"

[[httpPlugins]]
name = "vampire-port-guard"
addr = "127.0.0.1:$DASHBOARD_PORT"
path = "/api/frp/plugin"
ops = ["Login", "NewProxy"]
TOMLEOF
  chmod 600 "$VAMPIRE_DIR/frps.toml"

  cat > /etc/systemd/system/vampire-gateway.service << SVCEOF
[Unit]
Description=Vampire Hosting -- IPv4 Tunnel Engine (Port 20000)
After=network-online.target vampire-dashboard.service
Wants=network-online.target vampire-dashboard.service

[Service]
Type=simple
User=root
ExecStart=$BIN_DIR/frps -c $VAMPIRE_DIR/frps.toml
Restart=always
RestartSec=3s
TimeoutStopSec=2s
KillMode=mixed
StartLimitInterval=0
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
SVCEOF

  systemctl daemon-reload
  systemctl enable --now vampire-gateway >/dev/null 2>&1
  sleep 1
  systemctl restart vampire-gateway

  # Firewall rules for Tunnel (20000) and Vampire Dashboard (7500)
  if command -v ufw >/dev/null 2>&1; then
    ufw allow $DEFAULT_BIND_PORT/tcp >/dev/null 2>&1 || true
    ufw allow $DASHBOARD_PORT/tcp >/dev/null 2>&1 || true
  fi
  if command -v iptables >/dev/null 2>&1; then
    iptables -C INPUT -p tcp --dport $DEFAULT_BIND_PORT -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport $DEFAULT_BIND_PORT -j ACCEPT >/dev/null 2>&1 || true
    iptables -C INPUT -p tcp --dport $DASHBOARD_PORT -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport $DASHBOARD_PORT -j ACCEPT >/dev/null 2>&1 || true
  fi

  cat > "$VAMPIRE_DIR/gateway.env" << ENVEOF
PUBLIC_IP=$PUBLIC_IP
IPV4_MODE=$ipv4_mode
ADMIN_USER=$dash_user
BIND_PORT=$DEFAULT_BIND_PORT
DASHBOARD_PORT=$DASHBOARD_PORT
SETUP_DATE="$(date -u +"%Y-%m-%d %H:%M UTC")"
ENVEOF
  chmod 600 "$VAMPIRE_DIR/gateway.env"

  echo ""
  echo -e "${GREEN}${BOLD}[OK] VAMPIRE GATEWAY & CUSTOM DASHBOARD ARE LIVE (24/7)!${NC}"
  echo -e "${CYAN}================================================================================${NC}"
  echo -e "  Gateway IPv4:        ${GREEN}${BOLD}$PUBLIC_IP${NC}  (${PURPLE}${BOLD}${ipv4_mode^^} IPv4${NC})"
  echo -e "  Vampire Dashboard:   ${CYAN}${BOLD}http://$PUBLIC_IP:$DASHBOARD_PORT${NC}"
  echo -e "    * Username:        ${YELLOW}${BOLD}$dash_user${NC}"
  echo -e "    * Password:        ${YELLOW}${BOLD}$dash_pass${NC}"
  echo -e "  Admin Terminal TUI:  ${CYAN}${BOLD}sudo vampire admin${NC}  (Manage Shared IPv4 nodes & port assignments)"
  echo ""
  echo -e "${BOLD}${YELLOW}  RUN THIS 1-COMMAND ON YOUR NODE SERVER (Assigned Ports: $primary_ports):${NC}"
  echo -e "  ${GREEN}${BOLD}curl -sSL $INSTALL_URL | sudo bash -s -- node --server $PUBLIC_IP --token $primary_token${NC}"
  echo ""
  print_reserved_warning
  echo -e "${CYAN}================================================================================${NC}\n"
}

# ==============================================================================
# HOSTING ADMIN TERMINAL INTERFACE (`sudo vampire admin`)
# ==============================================================================
gateway_admin_cli() {
  if [ ! -f "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" ]; then
    log_error "Vampire Gateway is not installed on this machine. Run: sudo vampire gateway"
    exit 1
  fi

  local sub="${1:-}"
  if [ -n "$sub" ]; then
    shift || true
    case "$sub" in
      status|list)
        banner
        python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli summary
        return 0
        ;;
      create|add-node)
        python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli create-node "${1:-Shared-Node}" "${2:-}"
        return $?
        ;;
      assign)
        python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli assign-ports "${1:-}" "${2:-}"
        return $?
        ;;
      remove|del-node)
        python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli delete-node "${1:-}"
        return $?
        ;;
      api-key)
        python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli api-key "${1:-Hosting panel}"
        return $?
        ;;
      mode)
        python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli set-mode "${1:-dedicated}"
        return $?
        ;;
      passwd|credentials)
        python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli set-credentials "${1:-admin}" "${2:-}"
        return $?
        ;;
    esac
  fi

  # Interactive Hosting Admin Terminal Interface
  while true; do
    banner
    echo -e "${BOLD}${GREEN}=== VAMPIRE GATEWAY — HOSTING ADMIN TERMINAL INTERFACE ===${NC}"
    python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli summary
    echo ""
    echo -e "  ${BOLD}[1]${NC} Refresh IPv4 Sharing Status, Nodes & Live Traffic"
    echo -e "  ${CYAN}Example: 8907-9987,25565 · Limit primary before sharing. Ranges over 500 follow listeners.${NC}"
    echo -e "  ${BOLD}[2]${NC} Create New Node & Assign Ports (Generates 1-Command Installer)"
    echo -e "  ${BOLD}[3]${NC} Assign / Update Allowed Ports for an Existing Node"
    echo -e "  ${BOLD}[4]${NC} Add TCP/UDP Port Forward Rule (Single, Range, or 0-65535 Max)"
    echo -e "  ${BOLD}[5]${NC} Revoke / Remove a Node"
    echo -e "  ${BOLD}[6]${NC} Switch Gateway IPv4 Mode (Dedicated / Shared / Hosting Shared Reseller)"
    echo -e "  ${BOLD}[7]${NC} Change Vampire Dashboard (:7500) Username & Password"
    echo -e "  ${BOLD}[0]${NC} Exit Admin Terminal"
    echo ""

    local choice=""
    tty_read "  Select an option [0-7]: " choice
    echo ""
    case "$choice" in
      1)
        continue
        ;;
      2)
        local nname="" nports=""
        tty_read "  Enter new Node Name (e.g. Client-MC-1): " nname
        tty_read "  Enter Ports/Ranges to assign (e.g. 8907-9987,25565 — NOT 2244, 7500 or 20000): " nports
        python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli create-node "${nname:-Node}" "$nports" || true
        tty_read "  Press Enter to continue..." _pause
        ;;
      3)
        local nid="" nports=""
        tty_read "  Enter Node ID (from table above, e.g. primary): " nid
        tty_read "  Enter New Assigned Ports/Ranges (e.g. 8907-9987 or 8907-9987,25565): " nports
        python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli assign-ports "$nid" "$nports" || true
        tty_read "  Press Enter to continue..." _pause
        ;;
      4)
        local nid="" rports="" rproto=""
        tty_read "  Enter Target Node ID [default: primary]: " nid
        nid="${nid:-primary}"
        tty_read "  Enter Port / Range (8907-9987) / 0-65535 (do NOT use 2244, 7500 or 20000): " rports
        tty_read "  Enter Protocol [tcp / udp / both | default: both]: " rproto
        python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli add-rule "$nid" "$rports" "${rproto:-both}" || true
        tty_read "  Press Enter to continue..." _pause
        ;;
      5)
        local nid=""
        tty_read "  Enter Node ID to revoke: " nid
        python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli delete-node "$nid" || true
        tty_read "  Press Enter to continue..." _pause
        ;;
      6)
        local mchoice=""
        tty_read "  Enter mode (dedicated, shared or reseller): " mchoice
        python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli set-mode "$mchoice" || true
        tty_read "  Press Enter to continue..." _pause
        ;;
      7)
        local nu="" np=""
        tty_read "  Enter New Dashboard Username: " nu
        tty_read "  Enter New Dashboard Password: " np true
        python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli set-credentials "$nu" "$np" || true
        tty_read "  Press Enter to continue..." _pause
        ;;
      0|q|exit|"")
        echo -e "  ${GREEN}Exiting Vampire Admin Terminal.${NC}\n"
        break
        ;;
      *)
        log_warn "Invalid option: $choice"
        sleep 1
        ;;
    esac
  done
}

# ==============================================================================
# NODE SETUP (CONNECTS TO GATEWAY)
# ==============================================================================
setup_node() {
  local server_ip="" token=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --server|-s) server_ip="$2"; shift 2 ;;
      --token|-t)  token="$2";     shift 2 ;;
      *) shift ;;
    esac
  done

  banner
  echo -e "${BOLD}${GREEN}=== SETTING UP VAMPIRE NODE ===${NC}"
  print_reserved_warning
  echo ""

  if [ -z "$server_ip" ] || [ -z "$token" ]; then
    log_error "Gateway IP and Node Token are required!"
    echo "  Usage: sudo bash vampire.sh node --server <GATEWAY_IP> --token <NODE_TOKEN>"
    exit 1
  fi

  install_dependencies
  download_engine "frpc"
  install_vampire_cmd
  deploy_node_agent

  local local_pass
  local_pass=$(openssl rand -hex 12)

  mkdir -p "$VAMPIRE_DIR"
  cat > "$VAMPIRE_DIR/node.env" << ENVEOF
GATEWAY_IP=$server_ip
TOKEN=$token
BIND_PORT=$DEFAULT_BIND_PORT
DASHBOARD_PORT=$DASHBOARD_PORT
LOCAL_ADMIN_PASS=$local_pass
SETUP_DATE="$(date -u +"%Y-%m-%d %H:%M UTC")"
ENVEOF
  chmod 600 "$VAMPIRE_DIR/node.env"

  retire_success_page

  log_step "Handshaking with Vampire Gateway ($server_ip:$DASHBOARD_PORT)..."
  local sync_out
  if ! sync_out=$(python3 "$VAMPIRE_DIR/vampire_node_agent.py" --once --no-reload 2>&1); then
    log_error "Handshake with Gateway failed: $sync_out"
    log_error "Ensure Gateway is running v3.0+ and ports $DASHBOARD_PORT & $DEFAULT_BIND_PORT are open."
    exit 1
  fi

  local node_name gw_mode assigned_ports
  node_name=$(echo "$sync_out" | jq -r '.node_name // "Node"')
  gw_mode=$(echo "$sync_out" | jq -r '.gateway_mode // "dedicated"')
  assigned_ports=$(echo "$sync_out" | jq -r '.assigned_ports // "0-65535"')

  cat > /etc/systemd/system/vampire-node.service << SVCEOF
[Unit]
Description=Vampire Hosting -- Node Tunnel Client (Port 20000)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=$BIN_DIR/frpc -c $VAMPIRE_DIR/frpc.toml
Restart=always
RestartSec=3s
TimeoutStopSec=2s
KillMode=mixed
StartLimitInterval=0
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
SVCEOF

  cat > /etc/systemd/system/vampire-agent.service << SVCEOF
[Unit]
Description=Vampire Hosting -- Live Port & Dashboard Sync Agent
After=network-online.target vampire-node.service
Wants=network-online.target

[Service]
Type=simple
User=root
Environment=VAMPIRE_DIR=$VAMPIRE_DIR
Environment=FRPC_BIN=$BIN_DIR/frpc
ExecStart=/usr/bin/python3 $VAMPIRE_DIR/vampire_node_agent.py
Restart=always
RestartSec=3s
TimeoutStopSec=2s
KillMode=mixed

[Install]
WantedBy=multi-user.target
SVCEOF

  systemctl daemon-reload
  systemctl enable --now vampire-node vampire-agent >/dev/null 2>&1
  systemctl restart vampire-node vampire-agent
  sleep 2

  if systemctl is-active --quiet vampire-node; then
    echo ""
    echo -e "${GREEN}${BOLD}[OK] VAMPIRE NODE CONNECTED SUCCESSFULLY (24/7)!${NC}"
    echo -e "${CYAN}================================================================================${NC}"
    echo -e "  Node Name:           ${BOLD}$node_name${NC}"
    echo -e "  Gateway IPv4:        ${GREEN}${BOLD}$server_ip${NC}  (${PURPLE}${BOLD}${gw_mode^^} IPv4${NC})"
    echo -e "  Assigned Ports:      ${YELLOW}${BOLD}$assigned_ports${NC}"
    echo -e "  Port Dashboard:      ${CYAN}${BOLD}http://$server_ip:$DASHBOARD_PORT${NC}  (Manage TCP/UDP, 0-Max & Watch Traffic)"
    echo -e "  Test pages:          Off by default. Start with sudo vampire test <port>"
    echo -e "  SSH forwarding:      ${CYAN}sudo vampire setup ssh${NC}"
    echo ""
    print_reserved_warning
    echo -e "${CYAN}================================================================================${NC}\n"
  else
    log_error "Could not verify node tunnel. Check: journalctl -u vampire-node -n 30"
  fi
}

# ==============================================================================
# SSH SETUP
setup_ssh() {
  check_root
  if [ ! -f "$VAMPIRE_DIR/node.env" ]; then
    log_error "Run SSH setup on a Vampire node. Gateway admins can also use Set up SSH in the dashboard."
    return 1
  fi
  # Use this CLI's SSH wizard even if the installed background agent is older.
  # Process substitution keeps stdin attached to the user's terminal for passwd.
  python3 <(emit_node_agent) --ssh "$@"
}

# ==============================================================================
# ADD / REMOVE PORTS (SYNCED WITH VAMPIRE DASHBOARD :7500)
# ==============================================================================
add_port() {
  local port="${1:-}" proto="${2:-both}"

  if [ -z "$port" ]; then
    echo -e "${RED}Usage: sudo vampire add <port|range|0-65535|all> [tcp|udp|both]${NC}"
    print_reserved_warning
    exit 1
  fi

  if [ "$port" = "2244" ]; then
    log_error "⚠️ WARNING: Port 2244 CANNOT be used — it is in use to run the program!"
    exit 1
  fi
  if [ "$port" = "7500" ]; then
    log_error "⚠️ WARNING: Port 7500 CANNOT be used — it is reserved for our FRP / Vampire Dashboard!"
    exit 1
  fi
  if [ "$port" = "20000" ]; then
    log_error "⚠️ WARNING: Port 20000 CANNOT be used — it is reserved to run the IPv4 Routing Tunnel!"
    exit 1
  fi

  local spec="$port"
  [ "$spec" = "all" ] || [ "$spec" = "0-max" ] && spec="0-65535"

  if [ -f "$VAMPIRE_DIR/node.env" ]; then
    # shellcheck disable=SC1090
    source "$VAMPIRE_DIR/node.env"
    local resp http_code
    resp=$(curl -sS -w "\n%{http_code}" -X POST "http://${GATEWAY_IP}:${DASHBOARD_PORT:-7500}/api/rules" \
      -H "Content-Type: application/json" \
      -H "X-Vampire-Token: ${TOKEN}" \
      -d "{\"name\":\"CLI ${spec}\",\"proto\":\"${proto}\",\"ports\":\"${spec}\"}" 2>/dev/null || true)
    http_code=$(echo "$resp" | tail -n1)
    local body; body=$(echo "$resp" | sed '$d')
    if [ "$http_code" = "200" ]; then
      python3 "$VAMPIRE_DIR/vampire_node_agent.py" --once >/dev/null 2>&1 || true
      log_info "$(echo "$body" | jq -r '.message // "Port rule synced & live!"')"
      return 0
    else
      log_error "$(echo "$body" | jq -r '.error // "Failed to add port rule on Gateway"')"
      exit 1
    fi
  elif [ -f "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" ]; then
    python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli add-rule "primary" "$spec" "$proto"
    return $?
  else
    log_error "Neither Vampire Node nor Gateway is installed on this server."
    exit 1
  fi
}

remove_port() {
  local port="${1:-}"
  [ -n "$port" ] || { echo -e "${RED}Usage: sudo vampire remove <port|all>${NC}"; exit 1; }

  if [ -f "$VAMPIRE_DIR/node.env" ]; then
    # shellcheck disable=SC1090
    source "$VAMPIRE_DIR/node.env"
    curl -sS -X POST "http://${GATEWAY_IP}:${DASHBOARD_PORT:-7500}/api/rules/delete" \
      -H "Content-Type: application/json" \
      -H "X-Vampire-Token: ${TOKEN}" \
      -d "{\"port\":\"${port}\"}" >/dev/null 2>&1 || true
    python3 "$VAMPIRE_DIR/vampire_node_agent.py" --once >/dev/null 2>&1 || true
    log_info "Removed port rule '$port' and hot-reloaded tunnel."
  else
    log_warn "Manage rules from the Gateway Dashboard (:7500) or run on a connected Node."
  fi
}

# ==============================================================================
# ON-DEMAND NODE TEST PAGES
# Only stop the legacy unit installed by Vampire. Do not touch other web servers.
retire_success_page() {
  local unit=/etc/systemd/system/vampire-web.service
  if [[ -f "$unit" ]] && grep -Fxq 'WorkingDirectory=/var/www/vampire' "$unit" &&
      grep -Fxq 'ExecStart=/usr/bin/python3 -m http.server 8080' "$unit"; then
    systemctl disable --now vampire-web.service || return 1
  fi
}

manage_test_pages() {
  if [[ $# != 1 || ! -f "$VAMPIRE_DIR/node.env" ]]; then
    log_error "On a Vampire node, use: sudo vampire test <port> or sudo vampire test disable"
    return 1
  fi
  if [[ "$1" != disable ]]; then
    [[ "$1" =~ ^[0-9]{1,5}$ ]] || { log_error "Expected one port or disable."; return 1; }
    systemctl is-active --quiet vampire-agent || { log_error "Start the vampire-agent service first."; return 1; }
  fi
  retire_success_page
  python3 <(emit_node_agent) --test "$@"
}

# ==============================================================================
# STATUS & LOGS
# ==============================================================================
show_status() {
  banner
  echo -e "${BOLD}=== Vampire System Health =======================================================${NC}\n"

  local is_gw=false is_node=false

  if systemctl is-active --quiet vampire-dashboard 2>/dev/null; then
    echo -e "  ${GREEN}[RUNNING]${NC} ${BOLD}Vampire Custom Dashboard (Port $DASHBOARD_PORT)${NC}"
  fi

  if systemctl is-active --quiet vampire-gateway 2>/dev/null; then
    is_gw=true
    echo -e "  ${GREEN}[RUNNING]${NC} ${BOLD}Vampire Gateway Tunnel (Port $DEFAULT_BIND_PORT)${NC}"
    echo ""
    [ -f "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" ] && python3 "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" cli summary || true
    echo ""
  fi

  if systemctl is-active --quiet vampire-node 2>/dev/null; then
    is_node=true
    echo -e "  ${GREEN}[RUNNING]${NC} ${BOLD}Vampire Node Tunnel${NC}"
    if [ -f "$VAMPIRE_DIR/node.env" ]; then
      # shellcheck disable=SC1090
      source "$VAMPIRE_DIR/node.env" 2>/dev/null || true
      echo -e "    Gateway IP:      ${CYAN}${GATEWAY_IP:-?}${NC}"
      echo -e "    Port Dashboard:  ${CYAN}http://${GATEWAY_IP:-?}:${DASHBOARD_PORT:-7500}${NC}"
    fi
    echo ""
    if [ -f "$VAMPIRE_DIR/frpc.toml" ]; then
      echo -e "  ${BOLD}Active Forwarded Proxies:${NC}"
      grep -E '^name = |^type = |^remotePort = ' "$VAMPIRE_DIR/frpc.toml" 2>/dev/null | \
        paste - - - | awk '{gsub(/"/, ""); print "    * " $3 " (" toupper($6) ") -> Public Port " $9}' | head -n 40 || true
      echo ""
    fi
  fi

  systemctl is-active --quiet vampire-agent 2>/dev/null && \
    echo -e "  ${GREEN}[RUNNING]${NC} Vampire Live Sync Agent (Zero-Downtime Reload)" || true
  systemctl is-active --quiet vampire-watchdog 2>/dev/null && \
    echo -e "  ${GREEN}[RUNNING]${NC} Vampire Watchdog (Auto Self-Heal)" || true

  echo ""
  print_reserved_warning
  if ! $is_gw && ! $is_node; then
    echo -e "\n  ${YELLOW}No active Vampire tunnel yet.${NC}"
    echo -e "    Gateway:  sudo vampire gateway"
    echo -e "    Node:     sudo vampire node --server <IP> --token <TOKEN>"
  fi
  echo -e "\n${BOLD}================================================================================${NC}\n"
}

show_logs() {
  local svc="${1:-}"
  if [ "$svc" = "dashboard" ]; then
    journalctl -u vampire-dashboard -n 60 --no-pager
  elif systemctl is-active --quiet vampire-gateway 2>/dev/null && [ -z "$svc" -o "$svc" = "gateway" ]; then
    echo -e "${CYAN}${BOLD}=== Vampire Gateway & Dashboard Logs ===${NC}"
    journalctl -u vampire-dashboard -u vampire-gateway -n 60 --no-pager
  elif systemctl is-active --quiet vampire-node 2>/dev/null && [ -z "$svc" -o "$svc" = "node" ]; then
    echo -e "${CYAN}${BOLD}=== Vampire Node & Sync Agent Logs ===${NC}"
    journalctl -u vampire-node -u vampire-agent -n 60 --no-pager
  else
    log_warn "No active service. Try: journalctl -u vampire-dashboard -n 50 --no-pager"
  fi
}

do_update() {
  banner
  log_step "Downloading latest Vampire CLI from $INSTALL_URL..."
  if curl -fsSL "$INSTALL_URL" -o "$BIN_DIR/vampire.tmp" 2>/dev/null && head -n 2 "$BIN_DIR/vampire.tmp" | grep -q "bash"; then
    mv -f "$BIN_DIR/vampire.tmp" "$BIN_DIR/vampire"
    chmod +x "$BIN_DIR/vampire"
    log_info "Updated Vampire CLI successfully from $INSTALL_URL!"
  elif curl -fsSL "https://raw.githubusercontent.com/VampireHQ/vampire-ip-routing/main/vampire.sh" -o "$BIN_DIR/vampire.tmp" 2>/dev/null && head -n 2 "$BIN_DIR/vampire.tmp" | grep -q "bash"; then
    mv -f "$BIN_DIR/vampire.tmp" "$BIN_DIR/vampire"
    chmod +x "$BIN_DIR/vampire"
    log_info "Updated Vampire CLI successfully!"
  else
    rm -f "$BIN_DIR/vampire.tmp"
    log_error "Failed to download update."
  fi
}

# ==============================================================================
# GEMINI AI ASSISTANT
# ==============================================================================
GEMINI_SYSTEM_PROMPT="You are Vampire AI, the official technical support bot for VampireHosting (vampirenodes.in). Vampire v3.0 features a Custom Multi-Feature Vampire Dashboard on port 7500 (custom username/password chosen on gateway install), Dedicated, Shared IPv4 or Hosting Shared Reseller pools and VPS allocation managed via 'sudo vampire admin' or the web dashboard (:7500), TCP & UDP port forwarding including 0-Max (0-65535) all-ports with live per-port traffic & speed monitoring, and optional test pages (sudo vampire test <port> to start and sudo vampire test disable to stop). Always warn users NEVER to forward or bind apps to port 2244 (in use to run the program), port 7500 (reserved for Vampire FRP/Dashboard), or port 20000 (reserved to run the IPv4 tunnel)."

call_gemini() {
  local api_key="$1" query="$2"
  echo -e "\n  ${PURPLE}${DIM}Vampire AI is thinking...${NC}"
  local payload
  payload=$(jq -n --arg sys "$GEMINI_SYSTEM_PROMPT" --arg q "$query" \
    '{ system_instruction:{parts:[{text:$sys}]}, contents:[{role:"user",parts:[{text:$q}]}], generationConfig:{temperature:0.3,maxOutputTokens:1024} }')
  local response answer
  response=$(curl -s --connect-timeout 15 -X POST \
    "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.0-flash:generateContent?key=${api_key}" \
    -H "Content-Type: application/json" -d "$payload" 2>/dev/null)
  answer=$(echo "$response" | jq -r '.candidates[0].content.parts[0].text // empty' 2>/dev/null)
  if [ -n "$answer" ]; then
    echo -e "\n${PURPLE}${BOLD}  === Vampire AI ================================================================${NC}"
    echo "$answer" | sed 's/^/  /'
    echo -e "${PURPLE}${BOLD}  ===============================================================================${NC}"
  else
    local err; err=$(echo "$response" | jq -r '.error.message // "Unknown error"' 2>/dev/null)
    log_error "Gemini API error: $err"
  fi
}

vampire_ai() {
  local prompt="$*"
  local api_key="${GEMINI_API_KEY:-}"
  [ -z "$api_key" ] && [ -f "$VAMPIRE_DIR/gemini.key" ] && api_key=$(cat "$VAMPIRE_DIR/gemini.key")
  if [ -z "$api_key" ]; then
    tty_read "  Enter your Google Gemini API Key: " api_key
    [ -z "$api_key" ] && { log_error "API Key required."; exit 1; }
    mkdir -p "$VAMPIRE_DIR"
    echo "$api_key" > "$VAMPIRE_DIR/gemini.key"
    chmod 600 "$VAMPIRE_DIR/gemini.key"
  fi
  if [ -n "$prompt" ]; then call_gemini "$api_key" "$prompt"; return; fi
  while true; do
    local user_input=""
    tty_read "  You: " user_input
    [[ "${user_input:-}" =~ ^(exit|quit|bye)$ ]] && break
    [ -z "${user_input:-}" ] && continue
    call_gemini "$api_key" "$user_input"
  done
}

# ==============================================================================
# FAST INSTANT UNINSTALL (<1 SECOND -- NEVER BLOCKS ON SYSTEMD TIMEOUTS)
# ==============================================================================
uninstall_vampire() {
  banner
  echo -e "${RED}${BOLD}UNINSTALLING VAMPIRE IP ROUTER & DASHBOARD${NC}"
  local flag="${1:-}"
  if [ "$flag" != "-y" ] && [ "$flag" != "--yes" ] && [ "$flag" != "force" ]; then
    local confirm=""
    tty_read "  Are you sure? (y/yes to confirm): " confirm
    case "${confirm,,}" in
      y|yes) ;;
      *) echo "  Cancelled."; exit 0 ;;
    esac
  fi

  log_step "Stopping all Vampire services & processes instantly..."
  local svcs="vampire-watchdog vampire-dashboard vampire-gateway vampire-node vampire-agent vampire-web frps frpc"

  # 1. Remove unit files & wants symlinks FIRST so watchdog/systemd cannot auto-restart anything
  rm -f /etc/systemd/system/vampire-{dashboard,gateway,node,agent,web,watchdog}.service
  rm -f /etc/systemd/system/multi-user.target.wants/vampire-{dashboard,gateway,node,agent,web,watchdog}.service

  # 2. Send non-blocking SIGKILL via systemd + pkill so it never waits 90s on DefaultTimeoutStopSec
  for s in $svcs; do
    systemctl kill -s SIGKILL --kill-who=all "$s" 2>/dev/null || true
    systemctl stop --no-block "$s" 2>/dev/null || true
  done

  pkill -9 -f "$VAMPIRE_DIR/watchdog.sh" 2>/dev/null || true
  pkill -9 -f "$VAMPIRE_DIR/dashboard/vampire_dashboard.py" 2>/dev/null || true
  pkill -9 -f "$VAMPIRE_DIR/vampire_node_agent.py" 2>/dev/null || true
  pkill -9 -f "frps -c $VAMPIRE_DIR" 2>/dev/null || true
  pkill -9 -f "frpc -c $VAMPIRE_DIR" 2>/dev/null || true
  pkill -9 -f "http.server 9090" 2>/dev/null || true

  systemctl daemon-reload 2>/dev/null || true
  systemctl reset-failed 2>/dev/null || true

  # 3. Clean files and binaries
  rm -rf "$VAMPIRE_DIR" /var/www/vampire
  rm -f "$BIN_DIR/frps" "$BIN_DIR/frpc" "$BIN_DIR/vampire" "$BIN_DIR/vampire.tmp"
  log_info "Vampire completely removed in <1 second!"
}

# ==============================================================================
# MAIN DISPATCHER
# ==============================================================================
check_root "$@"
CMD="${1:-help}"; shift || true

case "$CMD" in
  gateway|server)               setup_gateway "$@"; setup_watchdog ;;
  node|client)                  setup_node "$@"; setup_watchdog ;;
  admin|panel|dashboard)        gateway_admin_cli "$@" ;;
  setup)
    sub="${1:-}"; shift || true
    if [ "$sub" = "ssh" ]; then setup_ssh "$@"; else
      echo -e "${RED}Unknown setup option: $sub. Did you mean: sudo vampire setup ssh${NC}"; exit 1
    fi
    ;;
  ssh)                          setup_ssh "$@" ;;
  247|24-7|always-on|keepalive) setup_247 "$@" ;;
  add|forward)                  add_port "$@" ;;
  remove|del)                   remove_port "$@" ;;
  test|page|web|landing|success) manage_test_pages "$@" ;;
  ai|ask|chat|support)          vampire_ai "$@" ;;
  status|health)                show_status ;;
  logs|log)                     show_logs "$@" ;;
  update|upgrade)               do_update ;;
  watchdog)                     setup_watchdog ;;
  uninstall)                    uninstall_vampire "$@" ;;
  version|-v)                   echo "Vampire IP Router v${VAMPIRE_VERSION}" ;;
  *)
    banner
    echo -e "${BOLD}  USAGE${NC}\n"
    echo -e "  ${BOLD}Gateway & Node Setup:${NC}"
    echo -e "    ${CYAN}sudo vampire gateway${NC}                         Setup Gateway + Custom Dashboard (:7500) + Dedicated/Shared IPv4"
    echo -e "    ${CYAN}sudo vampire node --server IP --token TOKEN${NC}  Connect Node Server (test pages off by default)"
    echo -e "    ${CYAN}sudo vampire admin${NC}                           Hosting admin terminal · dedicated, shared or reseller mode"
    echo -e "    ${CYAN}sudo vampire admin api-key <name>${NC}            Issue a provisioning API key"
    echo ""
    echo -e "  ${BOLD}Port Forwarding & SSH:${NC}"
    echo -e "    ${CYAN}sudo vampire add 0-65535 [tcp|udp|both]${NC}      Forward 0-Max ALL ports (excludes 2244, 7500 & 20000)"
    echo -e "    ${CYAN}sudo vampire add <port|range> [tcp|udp|both]${NC} Forward custom TCP/UDP port or range"
    echo -e "    ${CYAN}sudo vampire remove <port|all>${NC}               Remove a port forward rule"
    echo -e "    ${CYAN}sudo vampire setup ssh${NC}                       Auto-select public TCP port → SSH 22 [auto|public-port] [local-port]"
    echo ""
    echo -e "  ${BOLD}24/7 & Monitoring:${NC}"
    echo -e "    ${CYAN}sudo vampire 247${NC}                             Auto-config 24/7 uptime & SSH disconnect shield"
    echo -e "    ${CYAN}sudo vampire 247 app${NC}                         Daemonize any game/web app as a 24/7 service"
    echo -e "    ${CYAN}sudo vampire status${NC}                          Health, IPv4 mode, nodes & forwarded routes"
    echo -e "    ${CYAN}sudo vampire test <port>${NC}                     Start an HTTP and UDP test on an assigned node port"
    echo -e "    ${CYAN}sudo vampire test disable${NC}                    Stop all test pages on this node"
    echo -e "    ${CYAN}sudo vampire logs [gateway|node|dashboard]${NC}   View live service logs"
    echo -e "    ${CYAN}sudo vampire uninstall [-y]${NC}                  Instant <1s complete removal"
    echo ""
    print_reserved_warning
    echo -e "\n${CYAN}================================================================================${NC}\n"
    ;;
esac
