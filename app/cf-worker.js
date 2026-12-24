// Jiakuanyun pool B front door: VLESS over WebSocket on Cloudflare.
// Env: UUID (client credential), PROXYIP (landing host for TLS traffic
// whose target sits behind Cloudflare; the landing host routes by SNI,
// so the target sees the landing host's address as the exit).
import { connect } from "cloudflare:sockets";

export default {
  async fetch(request, env) {
    try {
    const upgrade = request.headers.get("Upgrade") || "";
    if (upgrade.toLowerCase() !== "websocket") {
      return new Response("jiakuanyun", { status: 200 });
    }
    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);
    server.accept();
    handle(server, env, request.headers.get("sec-websocket-protocol") || "")
      .catch(() => { try { server.close(); } catch (e) {} });
    return new Response(null, { status: 101, webSocket: client });
    } catch (e) { return new Response("err: " + (e && e.stack || e), { status: 500 }); }
  },
};

function uuidBytes(uuid) {
  const hex = uuid.replace(/-/g, "");
  const out = new Uint8Array(16);
  for (let i = 0; i < 16; i++) out[i] = parseInt(hex.substr(i * 2, 2), 16);
  return out;
}

async function handle(ws, env, earlyDataB64) {
  let remote = null;       // TCP socket
  let remoteWriter = null;
  let headerDone = false;
  let pending = new Uint8Array(0);

  const queue = [];
  let notify = null;
  ws.addEventListener("message", (event) => {
    queue.push(new Uint8Array(event.data));
    if (notify) { const n = notify; notify = null; n(); }
  });
  ws.addEventListener("close", () => { try { remote && remote.close(); } catch (e) {} });

  async function nextChunk() {
    while (!queue.length) await new Promise((r) => (notify = r));
    return queue.shift();
  }

  if (earlyDataB64) {
    try {
      const bin = atob(earlyDataB64.replace(/-/g, "+").replace(/_/g, "/"));
      const bytes = new Uint8Array(bin.length);
      for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
      queue.push(bytes);
    } catch (e) {}
  }

  // Read until the VLESS header is complete.
  while (!headerDone) {
    const chunk = await nextChunk();
    const merged = new Uint8Array(pending.length + chunk.length);
    merged.set(pending); merged.set(chunk, pending.length);
    pending = merged;
    if (pending.length < 18) continue;
    const version = pending[0];
    const expected = uuidBytes(env.UUID || "");
    for (let i = 0; i < 16; i++) {
      if (pending[1 + i] !== expected[i]) throw new Error("bad uuid");
    }
    const optLen = pending[17];
    const headLen = 18 + optLen + 1 + 2 + 1;
    if (pending.length < headLen) continue;
    const command = pending[18 + optLen];
    if (command !== 1) throw new Error("only tcp"); // 1 = TCP
    const port = (pending[19 + optLen] << 8) | pending[20 + optLen];
    const addrType = pending[21 + optLen];
    let offset = 22 + optLen;
    let host = "";
    if (addrType === 1) {
      if (pending.length < offset + 4) continue;
      host = [...pending.slice(offset, offset + 4)].join(".");
      offset += 4;
    } else if (addrType === 2) {
      if (pending.length < offset + 1) continue;
      const len = pending[offset];
      if (pending.length < offset + 1 + len) continue;
      host = new TextDecoder().decode(pending.slice(offset + 1, offset + 1 + len));
      offset += 1 + len;
    } else if (addrType === 3) {
      if (pending.length < offset + 16) continue;
      const parts = [];
      for (let i = 0; i < 16; i += 2) {
        parts.push(((pending[offset + i] << 8) | pending[offset + i + 1]).toString(16));
      }
      host = parts.join(":");
      offset += 16;
    } else {
      throw new Error("bad address type");
    }
    let payload = pending.slice(offset);
    headerDone = true;
    // Clients often send the VLESS header alone first; wait for the first
    // payload bytes so TLS detection sees the ClientHello.
    while (payload.length < 3) {
      const more = await nextChunk();
      const merged = new Uint8Array(payload.length + more.length);
      merged.set(payload); merged.set(more, payload.length);
      payload = merged;
    }

    // TLS traffic (ClientHello starts 0x16 0x03) goes through the landing
    // host so Cloudflare-fronted targets see the landing exit; anything
    // else connects directly.
    const isTls = payload.length > 2 && payload[0] === 0x16 && payload[1] === 0x03;
    const proxyip = (env.PROXYIP || "").trim();
    if (isTls && proxyip) {
      const [ph, pp] = proxyip.includes(":") && !proxyip.startsWith("[")
        ? [proxyip.slice(0, proxyip.lastIndexOf(":")), parseInt(proxyip.slice(proxyip.lastIndexOf(":") + 1)) || 443]
        : [proxyip, 443];
      remote = connect({ hostname: ph, port: pp });
    } else {
      remote = connect({ hostname: host, port });
    }
    remoteWriter = remote.writable.getWriter();
    ws.send(new Uint8Array([version, 0]));
    if (payload.length) await remoteWriter.write(payload);

    // remote -> ws
    (async () => {
      const reader = remote.readable.getReader();
      try {
        for (;;) {
          const { done, value } = await reader.read();
          if (done) break;
          if (value && value.length) ws.send(value);
        }
      } catch (e) {}
      try { ws.close(); } catch (e) {}
    })();
  }

  // ws -> remote
  for (;;) {
    const chunk = await nextChunk();
    await remoteWriter.write(chunk);
  }
}
