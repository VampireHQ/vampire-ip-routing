# Hosting Shared Reseller and provisioning API

One gateway shares its public IPv4 across VPSs. Each provider gets a pool of TCP and UDP ports and a separate key. For example, a provider with 40000–40999 can give VPS A ports 40000–40099 and VPS B ports 40100–40199. The VPSs can both run SSH locally on 22 using different public ports.

## Start in the dashboard

1. For a new gateway choose **3 · Hosting Shared Reseller**. On an existing installation, follow the [upgrade instructions](README.md) on the gateway and each VPS first. Back up /etc/vampire and keep console access. Update the CLI and dashboard on the gateway and the CLI and agent on the nodes.
2. Select **Nodes & IPv4 → Hosting Shared Reseller** or run `sudo vampire admin mode reseller` on the updated gateway. Existing assignments remain. If all ports are allocated, narrow an existing assignment first, keeping any management ports you use.
3. Select **New reseller**, enter the provider name and a free range, then copy the key shown once. The provider can sign in through **Node / Reseller** with this key. Rotate it if lost. Rotation invalidates the old key and reseller sessions. Existing VPS tokens are separate.
4. Use **Add a VPS**. As admin, choose the provider under **Allocate from**. Pick an explicit range or request a free block by size. Turn off automatic forwarding to publish only explicit rules.
5. Open **Connect** and run the supplied install command on the target Linux VPS. Check that it comes online before adding rules. This provisions routing for an existing VPS. You supply the VM and the gateway IP.

## Connect a hosting panel

Use a trusted HTTPS reverse proxy for remote access. The default dashboard listener on port 7500 uses HTTP. Keep direct access private and protect the agent-to-gateway network. Never send credentials over public HTTP. Keep keys, node tokens, install commands and API responses out of browser code and logs.

Use a reseller key for one provider. For gateway-wide provisioning, generate an admin key under **Settings → Provisioning API keys** or run `sudo vampire admin api-key "Hosting panel"`. Revoke it under Settings. Admin keys can manage all customers. Only an administrator login or local admin CLI can issue keys or change gateway mode.

This Bash example uses a reseller key and requires curl and jq. Replace the example hostname. The response includes a private install command. Deliver it only to the intended VPS operator.

```bash
base=https://panel.example.com/api
read -rsp 'Reseller API key: ' key && echo
api() {
  curl -fsS -H "Authorization: Bearer $key" -H 'Content-Type: application/json' "$@"
}
result=$(api "$base/nodes" -d '{"name":"VPS A","port_count":100,"auto_forward":false}') || exit 1
id=$(jq -er '.node.id' <<<"$result") || exit 1
jq '{public_ip, ports:.node.assigned_ports, install_command}' <<<"$result"
port=$(jq -r '.node.assigned_ports | split("-")[0]' <<<"$result")
# After the VPS connects, forward its first public TCP port to local SSH.
api "$base/ssh" -d "$(jq -nc --arg id "$id" --argjson p "$port" '{node_id:$id,public:$p,local:22}')"
unset key result
```

The SSH rule requires a working SSH service on the VPS. Connect using `ssh -p PUBLIC_PORT USER@GATEWAY_IP`. The API does not change SSH credentials.

## HTTP reference

Send `Authorization: Bearer KEY` and JSON request bodies. All paths below are relative to `/api`. For deletion use POST to the listed action. Save returned IDs. Check the resource list before retrying a creation after a timeout.

| Method and path | Fields or result |
| --- | --- |
| GET /overview | Visible pools, VPSs, rules and traffic |
| GET /nodes, GET /rules | Accessible nodes or rules |
| POST /nodes | Supply name and either assigned_ports (string) or port_count (positive integer). Optional auto_forward defaults to true. Admins supply reseller_id to use a pool. Returns node, public_ip and install_command. |
| POST /nodes/assign | node_id, assigned_ports such as `"40000-40099,40500"` |
| POST /nodes/auto | node_id, auto_forward (boolean) |
| POST /nodes/delete | node_id. Removes rules and revokes the VPS token. |
| POST /rules | node_id, name, ports (string), proto (tcp or udp), local_ip, local_port |
| POST /rules/toggle, POST /rules/delete | id of the rule |
| POST /ssh | node_id, public and local port numbers |

### Gateway administrator

| Method and path | Fields or result |
| --- | --- |
| GET /resellers, GET /keys | Pool records or key metadata |
| POST /resellers | `{"name":"North Hosting","assigned_ports":"40000-40999"}` returns reseller and api_key |
| POST /resellers/assign | reseller_id, assigned_ports. All current VPSs must still fit. |
| POST /resellers/rotate | reseller_id. Save the new api_key immediately. |
| POST /resellers/delete | reseller_id. Delete the pool's VPS allocations first. |
| POST /keys, POST /keys/delete | Admin session only. Supply name to create or id to revoke. |

Allocation skips gateway-reserved ports. Automatic selection requires a contiguous block. A 400 response indicates invalid input or a conflict, 401 indicates missing or revoked credentials, and 403 indicates insufficient permission. Errors include an error field.

Delete an allocation only when you intend to disconnect its VPS. Updated agents remove forwarding on the next explicit revocation response. Before reusing ports, verify the previous tunnel has closed, especially for offline or older agents. Remove all reseller pools before switching out of reseller mode.
