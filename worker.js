// ==============================================================================
// Cloudflare Worker — iproute.vampirenodes.in
//
// Routes:
//   GET  /           → bash installer (curl/wget) OR browser landing page
//   POST /api/chat   → Secured server-side Gemini AI proxy
//                      Key is kept 100% server-side. Zero-trust architecture.
// ==============================================================================

import vampireScript from "./vampire.sh";
import landingHtml from "./index.html";
import guideHtml from "./guide.html";

const SYSTEM_PROMPT = `You are Vampire AI, the technical support assistant for VampireHosting (vampirenodes.in). VampireHosting v3.0 provides 1-command 24/7 IP routing, a Custom Multi-Feature Vampire Dashboard on Port 7500 (custom username & password chosen during gateway install), Dedicated IPv4 vs Shared IPv4 node port allocation (managed via "sudo vampire admin" on the gateway terminal or via http://<GATEWAY_IP>:7500), TCP & UDP port forwarding including 0-Max (0-65535) all-ports with live per-port traffic & speed monitoring, and on-demand test pages (off by default, start with sudo vampire test <port>, stop with sudo vampire test disable). Key commands: "sudo vampire gateway", "sudo vampire node --server IP --token TOKEN", "sudo vampire admin", "sudo vampire add 0-65535 both", "sudo vampire add <port> [tcp|udp|both]", "sudo vampire setup ssh" (choose an assigned public port), "sudo vampire 247", "sudo vampire status". Always warn users NOT to forward or use Port 2244 (in use to run the program), Port 7500 (reserved for our FRP / Vampire Dashboard), or Port 20000 (reserved to run the IPv4 tunnel). Provide concise, copy-paste-ready Linux bash commands.`;

const TERMINAL_GUIDE = `
================================================================================
  VAMPIRE HOSTING v3.0 -- IP ROUTING & CUSTOM PORT DASHBOARD GUIDE
================================================================================

[!] WARNING -- RESERVED SYSTEM PORTS (DO NOT USE FOR YOUR APPS):
    * Port 2244  -- In use to run the program
    * Port 7500  -- Reserved for our FRP / Custom Vampire Dashboard
    * Port 20000 -- Reserved to run the IPv4 Routing Tunnel

1. STEP 1 (Gateway Server -- Prompts for Dashboard Login & Dedicated/Shared/Hosting Shared Reseller IPv4):
   curl -sSL https://iproute.vampirenodes.in | sudo bash -s -- gateway

2. STEP 2 (Node Server -- Test pages off by default):
   curl -sSL https://iproute.vampirenodes.in | sudo bash -s -- node --server <GATEWAY_IP> --token <TOKEN>

3. CUSTOM VAMPIRE PORT DASHBOARD (Port 7500):
   http://<GATEWAY_IP>:7500
   -> Manage TCP/UDP ports, 0-Max (0-65535) all-ports, Shared IPv4 & Watch Live Per-Port Traffic!

Option 3 Hosting Shared Reseller: in Nodes & IPv4 create a reseller pool from unused ports, then use Add a VPS inside the selected pool. The public IP stays the same. Use Settings for admin provisioning API keys. Keep credentials private. API guide: https://github.com/VampireHQ/vampire-ip-routing/blob/main/API.md

4. GATEWAY HOSTING ADMIN TERMINAL (Dedicated / Shared IPv4 Port Allocation):
   sudo vampire admin

5. FORWARD 0-MAX ALL PORTS OR CUSTOM PORTS (TCP & UDP):
   sudo vampire add 0-65535 both
   sudo vampire add <port|range> [tcp|udp|both]

6. SSH FORWARDING (existing node SSH listener):
   sudo vampire setup ssh
   -> Connect via: ssh -p <PUBLIC_PORT> USER@<GATEWAY_IP>

7. 24/7 UPTIME & DISCONNECT SHIELD:
   sudo vampire 247
   sudo vampire 247 run "java -Xmx4G -jar server.jar nogui"

8. OPTIONAL TEST PAGES ON THE NODE:
   sudo vampire test <port>
   http://<GATEWAY_IP>:<port>/
   sudo vampire test disable

Web Guide: https://iproute.vampirenodes.in/guide
================================================================================
`;

// ------------------------------------------------------------------------------
// In-Memory Rate Limiter (Protects against abuse and API quota exhaustion)
// ------------------------------------------------------------------------------
const ipRateLimit = new Map();

function isRateLimited(ip) {
  if (!ip) return false;
  const now = Date.now();
  const windowMs = 60 * 1000; // 1-minute window
  const maxRequests = 25;     // Max 25 requests/min per IP

  // Cleanup old entries if map grows large
  if (ipRateLimit.size > 500) {
    for (const [key, val] of ipRateLimit.entries()) {
      if (now - val.startTime > windowMs) ipRateLimit.delete(key);
    }
  }

  const record = ipRateLimit.get(ip);
  if (!record || now - record.startTime > windowMs) {
    ipRateLimit.set(ip, { count: 1, startTime: now });
    return false;
  }

  if (record.count >= maxRequests) {
    return true;
  }

  record.count++;
  return false;
}

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const method = request.method;
    const path = url.pathname.replace(/\/+$/, "") || "/";

    // ------------------------------------------------------------------
    // CORS pre-flight
    // ------------------------------------------------------------------
    if (method === "OPTIONS") {
      return corsResponse(request);
    }

    // ------------------------------------------------------------------
    // POST /api/chat — Server-side Gemini proxy
    // ------------------------------------------------------------------
    if (method === "POST" && path === "/api/chat") {
      return handleAI(request, env);
    }

    const userAgent = request.headers.get("User-Agent") || "";
    const accept    = request.headers.get("Accept") || "";
    const isTerminal = userAgent.includes("curl") ||
                       userAgent.includes("Wget") ||
                       userAgent.includes("wget") ||
                       (!accept.includes("text/html") && !accept.includes("*/*"));

    // ------------------------------------------------------------------
    // GET /guide — 24/7 Uptime & Disconnect Protection Guide
    // ------------------------------------------------------------------
    if (path === "/guide") {
      if (isTerminal) {
        return new Response(TERMINAL_GUIDE, {
          status: 200,
          headers: {
            "Content-Type": "text/plain; charset=utf-8",
            "Cache-Control": "public, max-age=300",
          },
        });
      }

      // Browser — serve 24/7 uptime & dashboard guide page
      return new Response(guideHtml, {
        status: 200,
        headers: {
          "Content-Type": "text/html; charset=utf-8",
          "Cache-Control": "public, max-age=300",
          "X-Content-Type-Options": "nosniff",
          "X-Frame-Options": "SAMEORIGIN",
        },
      });
    }

    // ------------------------------------------------------------------
    // GET / or /vampire.sh or /install.sh — curl/wget → bash script
    // ------------------------------------------------------------------
    if (isTerminal || path === "/vampire.sh" || path === "/install.sh" || url.searchParams.get("raw") === "1") {
      // Strip UTF-8 BOM if present and ensure clean LF line endings for bash
      const cleanScript = vampireScript.replace(/^\uFEFF/, "").replace(/\r\n/g, "\n");
      return new Response(cleanScript, {
        status: 200,
        headers: {
          "Content-Type": "text/plain; charset=utf-8",
          "Cache-Control": "no-store",
          "X-Content-Type-Options": "nosniff",
        },
      });
    }

    // Browser — serve full landing page with embedded AI chat from index.html
    return new Response(landingHtml, {
      status: 200,
      headers: {
        "Content-Type": "text/html; charset=utf-8",
        "Cache-Control": "public, max-age=300",
        "X-Content-Type-Options": "nosniff",
        "X-Frame-Options": "SAMEORIGIN",
        "Referrer-Policy": "strict-origin-when-cross-origin",
      },
    });
  },
};

// ==============================================================================
// AI Handler — all Gemini calls happen here, key NEVER sent to client
// ==============================================================================
async function handleAI(request, env) {
  const clientIP = request.headers.get("CF-Connecting-IP") || "unknown";

  // Rate Limiting Check
  if (isRateLimited(clientIP)) {
    return jsonResponse(
      { error: "Too many requests. Please wait a minute before sending more messages." },
      429,
      request
    );
  }

  const apiKey = env.GEMINI_API_KEY;
  if (!apiKey) {
    return jsonResponse(
      { error: "AI service is temporarily unconfigured. Please try again shortly." },
      503,
      request
    );
  }

  let body;
  try {
    body = await request.json();
  } catch {
    return jsonResponse({ error: "Invalid JSON body." }, 400, request);
  }

  // Validate and sanitize input message (max 1000 characters)
  const userMessage = (body.message || "").slice(0, 1000).trim();
  if (!userMessage) {
    return jsonResponse({ error: "Message is required." }, 400, request);
  }

  // Validate conversation history (sanitize to max 6 recent turns)
  const rawHistory = Array.isArray(body.history) ? body.history.slice(-6) : [];
  const safeHistory = rawHistory
    .filter((m) => m && typeof m.text === "string" && (m.role === "user" || m.role === "model"))
    .map((m) => ({
      role: m.role,
      parts: [{ text: String(m.text).slice(0, 1000) }],
    }));

  const contents = [
    ...safeHistory,
    { role: "user", parts: [{ text: userMessage }] },
  ];

  const geminiPayload = {
    system_instruction: { parts: [{ text: SYSTEM_PROMPT }] },
    contents,
    generationConfig: {
      temperature: 0.3,
      maxOutputTokens: 1024,
    },
  };

  // Supported high-performance models with fallback
  const models = ["gemini-2.5-flash", "gemini-flash-latest"];
  let geminiRes;
  let lastError = null;

  for (const model of models) {
    try {
      geminiRes = await fetch(
        `https://generativelanguage.googleapis.com/v1beta/models/${model}:generateContent?key=${apiKey}`,
        {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(geminiPayload),
        }
      );
      if (geminiRes.ok) break;
      const errData = await geminiRes.json();
      lastError = errData?.error?.message || `HTTP ${geminiRes.status}`;
    } catch (err) {
      lastError = err.message || "Network error contacting AI service.";
    }
  }

  if (!geminiRes || !geminiRes.ok) {
    return jsonResponse({ error: lastError || "Failed to generate AI response." }, 502, request);
  }

  let data;
  try {
    data = await geminiRes.json();
  } catch {
    return jsonResponse({ error: "Invalid response from AI engine." }, 502, request);
  }

  const text = data?.candidates?.[0]?.content?.parts?.[0]?.text;
  if (!text) {
    return jsonResponse({ error: "Empty response received from AI engine." }, 500, request);
  }

  return jsonResponse({ reply: text }, 200, request);
}

// ==============================================================================
// CORS & JSON Helpers
// ==============================================================================
const ALLOWED_ORIGINS = [
  "https://iproute.vampirenodes.in",
  "https://iproute-vampire.afzalkhan60432.workers.dev",
  "https://vampirenodes.in",
];

function getCorsOrigin(request) {
  const origin = request.headers.get("Origin") || "";
  if (!origin) return "https://iproute.vampirenodes.in";
  if (ALLOWED_ORIGINS.includes(origin) || origin.endsWith(".workers.dev") || origin.includes("localhost")) {
    return origin;
  }
  return "https://iproute.vampirenodes.in";
}

function corsResponse(request) {
  return new Response(null, {
    status: 204,
    headers: {
      "Access-Control-Allow-Origin": getCorsOrigin(request),
      "Access-Control-Allow-Methods": "POST, OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type",
      "Access-Control-Max-Age": "86400",
    },
  });
}

function jsonResponse(data, status = 200, request = null) {
  const origin = request ? getCorsOrigin(request) : "https://iproute.vampirenodes.in";
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      "Content-Type": "application/json",
      "Access-Control-Allow-Origin": origin,
      "Access-Control-Allow-Methods": "POST, OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type",
      "X-Content-Type-Options": "nosniff",
    },
  });
}
