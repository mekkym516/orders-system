// Supabase Edge Function: push
// بيبعت إشعار للموبايل حتى والشاشة مقفولة (Web Push).
// الداتابيز بتنادي الفانكشن دي لوحدها أول ما أوردر يوصل أو يتأكد، والمفاتيح بتتعمل لوحدها أول مرة.
// إعداد مرة واحدة: اعمل function باسم push، والصق الكود ده، واقفل "Verify JWT".

const env = (k) => Deno.env.get(k);
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const te = new TextEncoder();
const b64u = (b) => btoa(String.fromCharCode(...new Uint8Array(b))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const unb64u = (s) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((s.length + 3) % 4)), (c) => c.charCodeAt(0));
const cat = (...a) => { const o = new Uint8Array(a.reduce((n, x) => n + x.length, 0)); let i = 0; for (const x of a) { o.set(x, i); i += x.length; } return o; };
const subtle = crypto.subtle;

async function db(fn, args) {
  const key = env("SUPABASE_SERVICE_ROLE_KEY");
  const r = await fetch(`${env("SUPABASE_URL")}/rest/v1/rpc/${fn}`, {
    method: "POST",
    headers: { "Content-Type": "application/json", apikey: key, Authorization: `Bearer ${key}` },
    body: JSON.stringify(args || {}),
  });
  const t = await r.text();
  if (!r.ok) throw new Error(`db ${fn} ${r.status} ${t}`);
  return t ? JSON.parse(t) : null;
}

// مفاتيح VAPID: بتتعمل أول مرة وبتتحفظ في الداتابيز، ومحدش محتاج يلمسها
async function conf() {
  const c = await db("push_conf_get");
  if (!c.vapid) {
    const k = await subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
    const jwk = await subtle.exportKey("jwk", k.privateKey);
    c.vapid = await db("push_set_vapid", { p: { kty: jwk.kty, crv: jwk.crv, x: jwk.x, y: jwk.y, d: jwk.d } });
  }
  c.pub = b64u(cat(new Uint8Array([4]), unb64u(c.vapid.x), unb64u(c.vapid.y)));
  return c;
}

async function hmac(key, data) {
  const k = await subtle.importKey("raw", key, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return new Uint8Array(await subtle.sign("HMAC", k, data));
}

// تشفير الرسالة (RFC 8291, aes128gcm) بحيث الموبايل بس اللي يقدر يفتحها
async function encrypt(p256dh, auth, text) {
  const ua = unb64u(p256dh), secret = unb64u(auth);
  const eph = await subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]);
  const as = new Uint8Array(await subtle.exportKey("raw", eph.publicKey));
  const peer = await subtle.importKey("raw", ua, { name: "ECDH", namedCurve: "P-256" }, false, []);
  const shared = new Uint8Array(await subtle.deriveBits({ name: "ECDH", public: peer }, eph.privateKey, 256));
  const prkKey = await hmac(secret, shared);
  const ikm = await hmac(prkKey, cat(te.encode("WebPush: info\0"), ua, as, new Uint8Array([1])));
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const prk = await hmac(salt, ikm);
  const cek = (await hmac(prk, cat(te.encode("Content-Encoding: aes128gcm\0"), new Uint8Array([1])))).slice(0, 16);
  const nonce = (await hmac(prk, cat(te.encode("Content-Encoding: nonce\0"), new Uint8Array([1])))).slice(0, 12);
  const key = await subtle.importKey("raw", cek, "AES-GCM", false, ["encrypt"]);
  const ct = new Uint8Array(await subtle.encrypt({ name: "AES-GCM", iv: nonce }, key, cat(te.encode(text), new Uint8Array([2]))));
  const head = new Uint8Array(21); head.set(salt); new DataView(head.buffer).setUint32(16, 4096); head[20] = 65;
  return cat(head, as, ct);
}

async function vapidAuth(c, endpoint) {
  const key = await subtle.importKey("jwk", { kty: "EC", crv: "P-256", x: c.vapid.x, y: c.vapid.y, d: c.vapid.d }, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const h = b64u(te.encode(JSON.stringify({ typ: "JWT", alg: "ES256" })));
  const p = b64u(te.encode(JSON.stringify({ aud: new URL(endpoint).origin, exp: Math.floor(Date.now() / 1000) + 12 * 3600, sub: "mailto:orders@example.com" })));
  const sig = await subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, te.encode(`${h}.${p}`));
  return `vapid t=${h}.${p}.${b64u(sig)}, k=${c.pub}`;
}

async function send(c, s, msg) {
  try {
    const r = await fetch(s.endpoint, {
      method: "POST", signal: AbortSignal.timeout(10000),
      headers: { "Content-Encoding": "aes128gcm", "Content-Type": "application/octet-stream", TTL: "86400", Urgency: "high", Authorization: await vapidAuth(c, s.endpoint) },
      body: await encrypt(s.p256dh, s.auth, JSON.stringify(msg)),
    });
    // الموبايل لغى الاشتراك أو البرنامج اتمسح: نشيله
    if (r.status === 404 || r.status === 410) await db("push_drop", { p_endpoint: s.endpoint });
    return r.ok;
  } catch (e) { console.error(e); return false; }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  let b;
  try { b = await req.json(); } catch { return json({ error: "bad json" }, 400); }
  try {
    const c = await conf();
    if (b?.action === "key") return json({ key: c.pub });
    if (!c.hook || req.headers.get("x-push-key") !== c.hook) return json({ error: "bad key" }, 401);
    const list = await db("push_targets", { p_order: b.order, p_kind: b.kind });
    let sent = 0;
    for (const s of list || []) if (await send(c, s, { title: s.title, body: s.body, tag: "order-" + b.order })) sent++;
    return json({ ok: true, sent });
  } catch (e) {
    console.error(e);
    return json({ error: "حصل عطل في الإشعارات" }, 500);
  }
});
