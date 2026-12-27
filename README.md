# 🦇 Vampire — 1-Command IP Routing & Custom Port Management Dashboard

> **1-Command 24/7 IP Routing, Custom Multi-Feature Vampire Dashboard (`:7500`), Dedicated, Shared and Hosting Shared Reseller IPv4 Management, `0–Max` (`0–65535`) TCP/UDP Port Forwarding, Live Per-Port Traffic Monitor, and Disconnect Protection.**

Route and port forward traffic across your servers with persistent high-performance TCP/UDP tunnels, zero-downtime hot reloads, and full visual + terminal port control.

> [!WARNING]
> **Reserved System Ports — Do NOT Use for Your Apps or Forwarding:**
> - **Port `2244`** — **In use to run the program**
> - **Port `7500`** — Reserved for our **FRP / Custom Vampire Port Management Dashboard**
> - **Port `20000`** — Reserved to **run the IPv4 Routing Tunnel**
>
> *(When forwarding `0–Max` / `0–65535` on TCP & UDP, Vampire automatically skips and protects ports `2244`, `7500`, and `20000`.)*

---

## ⚡ How It Works

```
                        [ Internet / Public Users ]
                                    │
         (Traffic: TCP & UDP Ports, 0–65535 Max, SSH :8907, optional tests)
                                    ▼
                 ┌──────────────────────────────────────┐
                 │            Gateway Server            │
                 │  • Public IPv4 (Dedicated or Shared) │
                 │  • Custom Vampire Dashboard (:7500)  │
                 │  • IPv4 Tunnel Engine (:20000)       │
                 │  • Admin Terminal: sudo vampire admin│
                 └──────────────────┬───────────────────┘
                                    │
                                    │ 24/7 Zero-Downtime Tunnel
                                    ▼
                 ┌──────────────────────────────────────┐
                 │            Node Server(s)            │
                 │  • Runs Games, Web, Bots, Databases  │
                 │  • Ports 80 & 443 left FREE for you! │
                 │  • On-demand HTTP and UDP tests     │
                 └──────────────────────────────────────┘
```

---

## 🚀 1-Command Installation

### Step 1: On your Gateway Server

Run:
```bash
curl -sSL https://iproute.vampirenodes.in | sudo bash -s -- gateway
```
*(Or if cloned locally: `sudo bash vampire.sh gateway`)*

**What the Gateway installer prompts & configures:**
1. **Custom Dashboard Login:** Choose your own **Username** and **Password** for the Vampire Dashboard (`http://<GATEWAY_IP>:7500`).
2. **IPv4 Routing Mode Choice:**
   - **`[1] Dedicated IPv4`** — 1 Node receives full access to the Gateway IPv4, including **`0–Max` (`0–65535`)** TCP & UDP port forwarding.
   - **`[2] Shared IPv4`** — Multiple Nodes share the same Gateway IPv4. The Hosting Admin can check usage and assign specific ports or port ranges to each Node via `sudo vampire admin` or the Web Dashboard (`:7500`).
   - **`[3] Hosting Shared Reseller`** — Reserve a pool for each provider and let them create VPS allocations. [Setup and API guide](API.md)
3. **Outputs the ready-to-run 1-line command** for your Node server.

---

### Step 2: On your Node Server

Copy and run the command printed by Step 1 (or generated in `sudo vampire admin` / Dashboard):
```bash
curl -sSL https://iproute.vampirenodes.in | sudo bash -s -- node --server <GATEWAY_IP> --token <SECRET_TOKEN>
```

**Once connected:**
- **Ports `80` (HTTP) and `443` (HTTPS) are NOT claimed automatically** — zero conflicts or hassle when running Nginx, Caddy, Apache, or custom web apps!
- Test pages are disabled by default. Port 8080 is available for your applications.
- **Custom Vampire Dashboard** is live on **Port `7500`**: `http://<GATEWAY_IP>:7500`

---

## 🖥️ Custom Vampire Dashboard (`Port 7500`)

**Option 3 · Hosting Shared Reseller** lets each hosting provider split an assigned pool of ports among customer VPSs on your gateway IPv4. Select **Nodes & IPv4 → Hosting Shared Reseller → New reseller**. Use **Settings → Provisioning API keys** for hosting panel automation. [Read the setup and API guide](API.md) before distributing credentials.

Open `http://<GATEWAY_IP>:7500` and sign in with the **Username & Password** you chose during Gateway installation (or sign in with a **Node Token** for node-scoped access on Shared IPv4):

- **TCP & UDP Port Forwarding:** Forward single ports, mapped local-to-public ports (`LocalPort -> PublicPort`), or custom port ranges (`30000-30100`) on **TCP**, **UDP**, or **Both**.
- **`0–Max` (`0–65535`) All-Ports Forwarding:** Forward `0` to `65535` (max port) on **TCP**, **UDP**, or **TCP + UDP** in one click — with zero-downtime hot reload.
- **Watch Live Per-Port Traffic:** Monitor real-time **Download Speed (`KB/s`, `MB/s`)**, **Upload Speed**, **Total Traffic In / Out**, **Active Connections**, and **Online/Offline Status** for **each individual TCP & UDP port** plus a live bandwidth graph.
- **Port Checker & Live Test Pages:** Verify every forwarded port end-to-end with latency checks, and spin up temporary **Vampire Port Verification Webpages (`http://<GATEWAY_IP>:<PORT>`)** + **UDP Echo Responders** on any port before starting your real app.
- **Dedicated & Shared IPv4 Node Control:** Switch between Dedicated IPv4 and Shared IPv4, create customer Nodes, assign non-overlapping port allocations, and copy 1-command Node installers.
- **Built-in Reserved Port Guard:** Displays a permanent warning banner and blocks accidental forwarding of **Port `2244`** (In use to run the program), **Port `7500`** (Vampire FRP/Dashboard), and **Port `20000`** (IPv4 Tunnel).

---

## 🛠️ Gateway Hosting Admin Terminal (`sudo vampire admin`)

On your Gateway server, manage **Dedicated IPv4** and **Shared IPv4** sharing directly from an interactive terminal interface:

```bash
sudo vampire admin
```

**Admin Terminal capabilities:**
- Check all connected & waiting Nodes, IPv4 sharing mode, assigned port ranges, and live traffic per Node.
- Create new Shared IPv4 Nodes & assign custom TCP/UDP ports or ranges (automatically prevents port conflicts between nodes and blocks `2244`, `7500` & `20000`).
- Update port allocations for any existing Node in real time.
- Switch between **Dedicated IPv4**, **Shared IPv4** and **Hosting Shared Reseller**.
- Update Vampire Dashboard (`:7500`) Username & Password.

*(Direct CLI subcommands also supported: `sudo vampire admin status`, `sudo vampire admin create <name> <ports>`, `sudo vampire admin assign <node_id> <ports>`, `sudo vampire admin mode <dedicated|shared>`.)*

---

## ⚡ CLI Port Forwarding Commands

All CLI port rules sync automatically with the Vampire Dashboard (`:7500`) with zero tunnel drops:

- `sudo vampire add 0-65535 both` *(or `sudo vampire add all`)* — Forward **`0–Max` (`0–65535`)** TCP & UDP ports (auto-skips `2244`, `7500` & `20000`)
- `sudo vampire add <port> [tcp|udp|both]` — Forward a specific port (e.g. `sudo vampire add 25565 both`)
- `sudo vampire add <start-end> [tcp|udp|both]` — Forward a port range (e.g. `sudo vampire add 30000-30050 udp`)
- `sudo vampire remove <port|all>` — Remove a port forward rule

> [!CAUTION]
> Never bind applications to or forward **Port `2244`** (in use to run the program), **Port `7500`** (used for our FRP / Vampire Dashboard), or **Port `20000`** (used to run the IPv4 tunnel).

---

## On-demand test pages

Run these commands on the node. Replace 8907 with a free port assigned to that node.

~~~bash
sudo vampire test 8907
# After the agent syncs, open http://GATEWAY_IP:8907/
sudo vampire test disable
~~~

A test starts an HTTP page and UDP echo responder. Repeating a port is safe. Different ports can run together until disabled. The dashboard under Diagnostics uses the same list. Disable stops all tests for the current node at the next successful sync. It leaves ordinary rules and unrelated services intact. Test ports must be reachable through your gateway firewall.

On an older node, install the current CLI and run **sudo vampire test disable** once. This disables the old vampire-web service and clears that node's tests. Updating the gateway dashboard also removes the original built-in 8080 rule while preserving custom rules. Existing firewall settings are left alone.

## Create ports in the dashboard

Open **Port forwarding** and select the target node and protocol. Choose **Single port** to forward one public port to an optional different local port. Choose **Port range** and enter 8907 and 9987 to include both endpoints. Use **Custom list** for multiple entries such as 8907-9987,25565. Submit the form to save the forwarding rule.

A forwarding rule routes traffic to a running service. It does not start that service or open a firewall. Administrators can change the allowed ports under **Nodes & IPv4 → Assign Ports**.

To split a shared gateway between two nodes, first edit the primary assignment to **0–32767**. Then assign **32768–65535** to the second node. Pasted typographic dashes work. The first range is saved as **1-32767** because port zero cannot be bound. The allocation bar displays both ranges and the count of unassigned usable ports.

## IPv6-only SSH on an existing node

If the active TCP 22 rule targets 127.0.0.1:22 and SSH only answers on [::1]:22, install the updated node agent and restart vampire-agent. Run **sudo python3 /etc/vampire/vampire_node_agent.py --ssh22 ipv6** on that node. The agent compares the local IPv6 host key against the system public keys, enables a persistent node override and checks the public gateway SSH key. The dashboard still displays its configured target. The override only applies to an existing TCP 22 to 127.0.0.1:22 mapping and does not change SSH configuration or passwords. To revert, run **sudo python3 /etc/vampire/vampire_node_agent.py --ssh22 default**.

## Custom ranges and SSH

For a new installation, use this copy of `vampire.sh` on the gateway and the node. Use the same release on both machines.

On an existing installation, back up /etc/vampire first. The CLI update alone does not replace the dashboard service file. For a dashboard-only upgrade, use the two gateway commands below and refresh the browser. Run the following from the extracted project directory on each applicable Linux server. This preserves the existing state and credentials.

~~~bash
sudo install -m 755 vampire.sh /usr/local/bin/vampire
# Gateway only
sudo install -m 755 dashboard/vampire_dashboard.py /etc/vampire/dashboard/vampire_dashboard.py
sudo systemctl restart vampire-dashboard
# Node only
sudo install -m 755 dashboard/vampire_node_agent.py /etc/vampire/vampire_node_agent.py
sudo systemctl restart vampire-agent
~~~

Use Assign Ports under Registered Nodes or run the commands below on the gateway. Narrowing an assignment stops forwarding outside the new range after sync. Keep an independent management connection open. Switching modes preserves allocations.

~~~bash
sudo vampire admin assign primary 8907-9987
# Optional, to share the address with another node
sudo vampire admin mode shared
sudo vampire admin create Second 9988-10999
~~~

Assignments are inclusive. Comma-separated lists work too. A large rule above 500 usable ports forwards active listeners as they appear. Auto-forwarding follows listening services within the assignment. Ports 2244, 7500, 17400, 17500 and 20000 are reserved.

On the node, run **sudo vampire setup ssh**. The command uses the assigned gateway IP, chooses an unused assigned public TCP port and maps it to local SSH port 22. It checks the SSH host key through the gateway before offering to change the local root password with passwd. Press Enter to keep the current password. The command leaves SSH login policy unchanged. Keep your console open until a second connection works.

On an installed node the CLI includes the SSH wizard, so updating just the CLI is enough if the gateway already supports the SSH API. The wizard requires a running sync agent and ssh-keyscan from the OpenSSH client. For older installations listening only on port 24, use **sudo vampire setup ssh auto 24**. To set the public and local ports explicitly without the password prompt, use the example below.

~~~bash
sudo vampire setup ssh 8907 22
# From your client after the next sync
ssh -p 8907 USER@GATEWAY_IP
~~~

The CLI checks IPv4 loopback (127.0.0.1) and then IPv6 loopback (::1). IPv6 forwarding requires an updated gateway dashboard. If ssh-keyscan fails locally but the listener returns an SSH banner, the CLI uses the public host key files in /etc/ssh for comparison. It still requires a matching key through the gateway before asking about the root password. The dashboard **Set up SSH** button saves a mapping without checking the local service. Allow the public TCP port through the gateway firewall. Verify access in another session. This keeps existing SSH authentication, accounts and listeners unchanged. Other explicit rules and auto-forwarding can still expose the original port. Remove old rules and review automatic forwarding if needed.

---

## 🛡️ 24/7 Disconnect Protection & App Daemonizer

Prevent SSH disconnects from closing your processes, tunnels, and servers:

```bash
sudo vampire 247
```

Daemonize any game server, web app, or bot into an auto-restarting 24/7 background systemd service:
```bash
sudo vampire 247 run "java -Xmx4G -jar server.jar nogui"
```

---

## 📋 Commands Reference

| Command | Description |
| :--- | :--- |
| `sudo vampire gateway` | Setup Gateway + Custom Dashboard (`:7500`) + Dedicated/Shared IPv4 |
| `sudo vampire node --server <IP> --token <TOKEN>` | Connect node with no automatic test page |
| `sudo vampire admin` | Launch Gateway Hosting Admin Terminal (Shared IPv4 & Node Port Allocation) |
| `sudo vampire add 0-65535 [tcp\|udp\|both]` | Forward `0–Max` (`0–65535`) TCP & UDP ports (skips `2244`, `7500` & `20000`) |
| `sudo vampire add <port\|range> [proto]` | Forward a specific port or range (`tcp`, `udp`, or `both`) |
| `sudo vampire remove <port\|all>` | Remove a port forward rule |
| `sudo vampire setup ssh` | Choose a public port and an existing local SSH port |
| `sudo vampire 247` | Enable 24/7 uptime & anti-SSH-disconnect shield |
| `sudo vampire 247 app` | Interactive 24/7 service daemonizer wizard |
| `sudo vampire status` | Check service health, IPv4 mode, nodes & active routes |
| `sudo vampire logs [gateway\|node\|dashboard]` | View real-time tunnel & dashboard logs |
| `sudo vampire test <port>` | Start a test page on an assigned port |
| `sudo vampire test disable` | Stop all test pages on this node |
| `sudo vampire update` | Update vampire CLI to latest release |
| `sudo vampire uninstall [-y]` | Instant `<1s` complete removal of all Vampire services |

---

## 🌐 Web Endpoints Summary

| Port | Purpose | Notes |
| :--- | :--- | :--- |
| **`<GATEWAY_IP>:2244`** | **Program Runtime Port** | In use to run the program (**Reserved — Do NOT Forward**) |
| **`http://<GATEWAY_IP>:7500`** | **Custom Vampire Dashboard** | Port Management (TCP/UDP, `0–Max`), Live Traffic & Shared IPv4 (**Reserved — Do NOT Forward**) |
| **`<GATEWAY_IP>:20000`** | **IPv4 Tunnel Engine** | High-speed Gateway ↔ Node tunnel (**Reserved — Do NOT Forward**) |
| `http://<GATEWAY_IP>:<port>/` | Optional HTTP test | Available only after a test is requested |
