import dashboardHtml from "./dashboard.html";

const SESSION_COOKIE = "st_session";
const SESSION_TTL_S = 30 * 24 * 3600;
const MAX_FAILS_PER_IP = 10; // per 15 minutes
const MAX_FAILS_GLOBAL = 100; // per hour, across all IPs
const DAY_RE = /^\d{4}-\d{2}-\d{2}$/;

const enc = new TextEncoder();

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const { pathname } = url;
    const method = request.method;

    try {
      if (method === "GET" && (pathname === "/" || pathname === "/index.html")) return dashboard();
      if (method === "POST" && pathname === "/api/login") return await login(request, env);
      if (method === "POST" && pathname === "/api/logout") return logout();
      if (method === "GET" && pathname === "/api/session") {
        return (await hasSession(request, env)) ? json({ ok: true }) : json({ ok: false }, 401);
      }
      if (method === "GET" && pathname === "/api/summary") {
        if (!(await hasSession(request, env))) return json({ error: "unauthorized" }, 401);
        return await summary(url, env);
      }
      if (method === "POST" && pathname === "/api/ingest") return await ingest(request, env);
      if (method === "GET" && pathname === "/api/health") return json({ ok: true });
      return json({ error: "not found" }, 404);
    } catch (err) {
      console.error(err);
      return json({ error: "server error" }, 500);
    }
  },
};

// ---------- dashboard ----------

function dashboard() {
  const nonce = b64url(crypto.getRandomValues(new Uint8Array(16)));
  return new Response(dashboardHtml.replaceAll("__NONCE__", nonce), {
    headers: {
      "content-type": "text/html; charset=utf-8",
      "cache-control": "no-store",
      "content-security-policy": `default-src 'self'; script-src 'nonce-${nonce}'; style-src 'nonce-${nonce}'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'`,
      "x-content-type-options": "nosniff",
      "referrer-policy": "no-referrer",
    },
  });
}

// ---------- viewer auth ----------

async function login(request, env) {
  if (!env.PASSPHRASE || !env.SESSION_SECRET) return json({ error: "server not configured" }, 500);
  const ip = request.headers.get("cf-connecting-ip") || "unknown";
  const now = Math.floor(Date.now() / 1000);

  const counts = await env.DB.prepare(
    `SELECT
       (SELECT COUNT(*) FROM login_failures WHERE ip = ?1 AND ts > ?2) AS ip_fails,
       (SELECT COUNT(*) FROM login_failures WHERE ts > ?3) AS all_fails`
  ).bind(ip, now - 15 * 60, now - 3600).first();
  if (counts.ip_fails >= MAX_FAILS_PER_IP || counts.all_fails >= MAX_FAILS_GLOBAL) {
    return json({ error: "too many attempts, try again later" }, 429);
  }

  let body;
  try {
    body = await request.json();
  } catch {
    return json({ error: "bad request" }, 400);
  }
  const given = normalizePassphrase(String(body?.passphrase ?? ""));
  const expected = normalizePassphrase(env.PASSPHRASE);
  const ok = timingSafeEqual(await sha256(given), await sha256(expected));

  if (!ok) {
    await env.DB.batch([
      env.DB.prepare("INSERT INTO login_failures (ip, ts) VALUES (?1, ?2)").bind(ip, now),
      env.DB.prepare("DELETE FROM login_failures WHERE ts < ?1").bind(now - 86400),
    ]);
    return json({ error: "wrong passphrase" }, 401);
  }

  const exp = now + SESSION_TTL_S;
  const sig = await sessionSig(env, exp);
  return json({ ok: true }, 200, {
    "set-cookie": `${SESSION_COOKIE}=${exp}.${sig}; Path=/; Max-Age=${SESSION_TTL_S}; HttpOnly; Secure; SameSite=Strict`,
  });
}

function logout() {
  return json({ ok: true }, 200, {
    "set-cookie": `${SESSION_COOKIE}=; Path=/; Max-Age=0; HttpOnly; Secure; SameSite=Strict`,
  });
}

function normalizePassphrase(s) {
  return s.trim().toLowerCase();
}

// The signature covers the passphrase too, so changing PASSPHRASE logs everyone out.
async function sessionSig(env, exp) {
  const key = await crypto.subtle.importKey(
    "raw",
    enc.encode(env.SESSION_SECRET),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"]
  );
  const mac = await crypto.subtle.sign("HMAC", key, enc.encode(`${exp}|${normalizePassphrase(env.PASSPHRASE)}`));
  return b64url(new Uint8Array(mac));
}

async function hasSession(request, env) {
  if (!env.PASSPHRASE || !env.SESSION_SECRET) return false;
  const cookie = request.headers.get("cookie") || "";
  const m = cookie.match(new RegExp(`(?:^|;\\s*)${SESSION_COOKIE}=(\\d+)\\.([A-Za-z0-9_-]+)`));
  if (!m) return false;
  const exp = Number(m[1]);
  if (!(exp > Date.now() / 1000)) return false;
  const expected = await sessionSig(env, exp);
  return timingSafeEqual(enc.encode(m[2]), enc.encode(expected));
}

// ---------- data for the dashboard ----------

async function summary(url, env) {
  const from = url.searchParams.get("from");
  const to = url.searchParams.get("to");
  if (!DAY_RE.test(from || "") || !DAY_RE.test(to || "") || from > to) {
    return json({ error: "from/to must be YYYY-MM-DD" }, 400);
  }
  const [devices, usage] = await env.DB.batch([
    env.DB.prepare("SELECT id, name, platform, last_seen FROM devices ORDER BY name"),
    env.DB.prepare(
      "SELECT device_id, day, app_id, app_name, seconds FROM usage WHERE day BETWEEN ?1 AND ?2 AND seconds > 0"
    ).bind(from, to),
  ]);
  return json({ now: Math.floor(Date.now() / 1000), devices: devices.results, usage: usage.results });
}

// ---------- device uploads ----------

// Body: { days: [ { day: "YYYY-MM-DD", apps: [ { id, name, seconds } ] } ] }
// `seconds` is the running total for that app on that day; uploads overwrite earlier values.
async function ingest(request, env) {
  const auth = request.headers.get("authorization") || "";
  const token = auth.startsWith("Bearer ") ? auth.slice(7).trim() : "";
  if (!token) return json({ error: "unauthorized" }, 401);
  const device = await env.DB.prepare("SELECT id FROM devices WHERE token_hash = ?1")
    .bind(hex(await sha256(token)))
    .first();
  if (!device) return json({ error: "unauthorized" }, 401);

  let body;
  try {
    body = await request.json();
  } catch {
    return json({ error: "bad json" }, 400);
  }
  const days = Array.isArray(body?.days) ? body.days : null;
  if (!days || days.length > 3) return json({ error: "days must be an array of at most 3" }, 400);

  const stmts = [];
  const upsert = env.DB.prepare(
    `INSERT INTO usage (device_id, day, app_id, app_name, seconds) VALUES (?1, ?2, ?3, ?4, ?5)
     ON CONFLICT (device_id, day, app_id) DO UPDATE SET app_name = excluded.app_name, seconds = excluded.seconds`
  );
  for (const d of days) {
    if (!DAY_RE.test(d?.day || "") || !Array.isArray(d.apps) || d.apps.length > 1000) {
      return json({ error: "invalid day entry" }, 400);
    }
    for (const a of d.apps) {
      const id = String(a?.id ?? "").slice(0, 200);
      const name = String(a?.name ?? id).slice(0, 200) || id;
      const seconds = Math.round(Number(a?.seconds));
      if (!id || !Number.isFinite(seconds) || seconds < 0 || seconds > 86400) {
        return json({ error: "invalid app entry" }, 400);
      }
      stmts.push(upsert.bind(device.id, d.day, id, name, seconds));
    }
  }
  stmts.push(
    env.DB.prepare("UPDATE devices SET last_seen = ?1 WHERE id = ?2").bind(Math.floor(Date.now() / 1000), device.id)
  );
  await env.DB.batch(stmts);
  return json({ ok: true, rows: stmts.length - 1 });
}

// ---------- helpers ----------

function json(data, status = 200, headers = {}) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { "content-type": "application/json", "cache-control": "no-store", ...headers },
  });
}

async function sha256(s) {
  return new Uint8Array(await crypto.subtle.digest("SHA-256", enc.encode(s)));
}

function timingSafeEqual(a, b) {
  if (a.byteLength !== b.byteLength) return false;
  if (crypto.subtle.timingSafeEqual) return crypto.subtle.timingSafeEqual(a, b);
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}

function hex(bytes) {
  return [...bytes].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function b64url(bytes) {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
