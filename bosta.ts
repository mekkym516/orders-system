// Supabase Edge Function: bosta
// بيعمل شحنات بوسطة ويطبع البوالص ويستقبل حالة الشحنات.
// التركيب:
// 1) اعمل function باسم bosta في Supabase، والصق الكود، واقفل "Verify JWT".
// 2) في Supabase > Edge Functions > Secrets حط:
//      BOSTA_API_KEY   مفتاح بوسطة (Settings > API Integration، صلاحية Read/Write تكفي)
//      BOSTA_HOOK_KEY  أي كلمة سر طويلة من عندك
// 3) في بوسطة > Settings > API Integration > Set Up Your Webhook:
//      Webhook URL = لينك الـ function، واسم المفتاح x-hook-key، وقيمته نفس BOSTA_HOOK_KEY
const env = (k) => Deno.env.get(k);
const API = () => env("BOSTA_API_URL") || "https://app.bosta.co/api/v2";
const EGYPT = "60e4482c7cb7d4bc4849c4d5";
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });

async function db(fn, args, auth) {
  const key = auth ? env("SUPABASE_ANON_KEY") : env("SUPABASE_SERVICE_ROLE_KEY");
  const r = await fetch(`${env("SUPABASE_URL")}/rest/v1/rpc/${fn}`, {
    method: "POST",
    headers: { "Content-Type": "application/json", apikey: key, Authorization: auth || `Bearer ${key}` },
    body: JSON.stringify(args || {}),
  });
  const t = await r.text();
  if (!r.ok) throw new Error(`db ${fn} ${r.status} ${t}`);
  return t ? JSON.parse(t) : null;
}

async function bosta(method, path, body) {
  const r = await fetch(API() + path, {
    method, signal: AbortSignal.timeout(20000),
    headers: { "Content-Type": "application/json", Authorization: env("BOSTA_API_KEY") },
    body: body && JSON.stringify(body),
  });
  let d = null;
  try { d = await r.json(); } catch { /* الرد مش JSON */ }
  return { status: r.status, ok: r.ok && d?.success !== false, d };
}
const rows = (d) => Array.isArray(d?.data) ? d.data : d?.data?.list ?? [];

export function payload(o) {
  const name = String(o.customer).trim().split(/\s+/);
  const items = String(o.items || "");
  const count = items.split(" + ").reduce((a, p) => a + (parseInt(p) || 1), 0);
  const a = o.bosta_addr;
  return {
    type: 10,
    specs: { packageType: env("BOSTA_PACKAGE") || "Small", packageDetails: { itemsCount: count, description: items.slice(0, 250) || `أوردر ${o.order_no}` } },
    cod: Number(o.amount) || 0,
    notes: o.note || "",
    businessReference: o.order_no,
    dropOffAddress: { city: a.city, districtId: a.district_id, firstLine: o.address },
    receiver: { firstName: name[0], lastName: name.slice(1).join(" ") || "-", phone: phone(o.phone), ...(a.phone2 && phone(a.phone2) ? { secondPhone: phone(a.phone2) } : {}) },
    allowToOpenPackage: a.open === true,
  };
}
const phone = (p) => String(p || "").replace(/[٠-٩]/g, (d) => String("٠١٢٣٤٥٦٧٨٩".indexOf(d))).replace(/\D/g, "").replace(/^(00)?20(?=1)/, "0");

async function ship(ids) {
  // الحجز بيمنع إن نفس الأوردر يتبعت مرتين لو حد داس مرتين
  const list = await db("bosta_claim", { p_ids: ids });
  const out = [];
  for (const o of list) {
    let r, code = null, error = null, unknown = false;
    try { r = await bosta("POST", "/deliveries?apiVersion=1", payload(o)); } catch { unknown = true; }
    if (r) {
      code = r.ok ? (r.d?.data ?? r.d)?.trackingNumber : null;
      // رد ناجح من غير كود أو عطل في السيرفر: ممكن الشحنة تكون اتعملت، فمنبعتهاش تاني لوحدنا
      if (!code && (r.ok || r.status >= 500)) unknown = true;
      else if (!code) error = r.status === 401 || r.status === 403 ? "مفتاح بوسطة مش شغال" : String(r.d?.message || `بوسطة رفضت (${r.status})`);
    }
    await db("bosta_done", { p_id: o.id, p_code: code && String(code), p_error: error, p_unknown: unknown });
    out.push({ id: o.id, code: code && String(code), error, unknown });
  }
  return out;
}

async function hook(b) {
  const code = String(b?.trackingNumber ?? ""), state = Number(b?.state?.code ?? b?.state);
  if (!code || !state) return json({ error: "bad event" }, 400);
  await db("bosta_event", {
    p_code: code, p_state: state, p_type: String(b.type ?? ""), p_note: b.exceptionReason ?? null,
    p_at: new Date(Number(b.timeStamp) || Date.now()).toISOString(),
  });
  return json({ ok: true });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  let b;
  try { b = await req.json(); } catch { return json({ error: "bad json" }, 400); }
  try {
    if (!b?.action) {
      const k = env("BOSTA_HOOK_KEY");
      if (!k || req.headers.get("x-hook-key") !== k) return json({ error: "bad key" }, 401);
      return await hook(b);
    }
    const auth = req.headers.get("authorization") || "";
    const needAdmin = ["ship", "awb", "locations", "pickup"].includes(b.action);
    let allowed = false;
    // الشحن وطباعة البوالص: المدير أو موظف الشحن
    try {
      allowed = needAdmin
        ? (await db("is_admin", {}, auth)) === true || (await db("is_shipper", {}, auth)) === true
        : await db("is_active", {}, auth);
    } catch { /* توكن مش سليم */ }
    if (allowed !== true) return json({ error: needAdmin ? "الخطوة دي للمدير أو موظف الشحن" : "ادخل بحسابك الأول" }, 401);
    if (!env("BOSTA_API_KEY")) return json({ error: "مفتاح بوسطة لسه متحطش في Supabase" });

    if (b.action === "cities") {
      const r = await bosta("GET", `/cities?countryId=${EGYPT}`);
      return json({ data: rows(r.d).filter((c) => c.dropOffAvailability !== false).map((c) => ({ id: c._id, name: c.name, ar: c.nameAr || c.name })) });
    }
    if (b.action === "districts") {
      const r = await bosta("GET", `/cities/${encodeURIComponent(String(b.city))}/districts`);
      return json({ data: rows(r.d).filter((c) => c.dropOffAvailability !== false).map((c) => ({ id: c.districtId, name: c.districtName, ar: c.districtOtherName || c.districtName, zone: c.zoneOtherName || c.zoneName || "" })) });
    }
    if (b.action === "ship") {
      if (!Array.isArray(b.ids) || !b.ids.length || b.ids.length > 5) return json({ error: "من 1 لـ 5 أوردرات في المرة" });
      return json({ data: await ship(b.ids) });
    }
    if (b.action === "awb") {
      const codes = (b.codes || []).map(String).filter((c) => /^[0-9A-Za-z-]+$/.test(c));
      if (!codes.length || codes.length > 50) return json({ error: "من 1 لـ 50 بوليصة في المرة" });
      const r = await bosta("POST", "/deliveries/mass-awb", { trackingNumbers: codes.join(","), requestedAwbType: b.size === "A6" ? "A6" : "A4", lang: "ar" });
      const x = r.d?.data, pdf = typeof x === "string" ? x : x?.awb ?? x?.data;
      if (!r.ok || typeof pdf !== "string") return json({ error: "بوسطة مرجعتش البوالص: " + (r.d?.message || r.status) });
      return json({ data: pdf });
    }
    // أماكن الاستلام المتسجلة في حساب بوسطة
    if (b.action === "locations") {
      const r = await bosta("GET", "/pickup-locations");
      if (!r.ok) return json({ error: "بوسطة مرجعتش أماكن الاستلام: " + (r.d?.message || r.status) });
      const l = Array.isArray(r.d?.data) ? r.d.data : r.d?.data?.list ?? r.d?.data?.pickupLocations ?? r.d?.data?.locations ?? [];
      return json({ data: l.map((x) => {
        const a = x.address || {}, c = (x.contacts || x.contactPersons || [])[0] || x.contactPerson || {};
        return { id: x._id || x.id, name: x.locationName || x.name || a.firstLine || "مكان الاستلام", def: !!(x.isDefault || x.default),
          addr: [a.city?.nameAr || a.city?.name || (typeof a.city === "string" ? a.city : ""), a.zone?.nameAr || a.zone?.name || a.district?.nameAr || a.district?.name || "", a.firstLine || ""].filter(Boolean).join("، "),
          contact: { name: c.name || "", phone: c.phone || "" } };
      }).filter((x) => x.id) });
    }
    // طلب مندوب يستلم الشحنات
    if (b.action === "pickup") {
      const slots = ["10:00 to 13:00", "13:00 to 16:00"];
      const n = Math.floor(Number(b.parcels));
      if (!b.location || !/^\d{4}-\d{2}-\d{2}$/.test(String(b.date)) || !slots.includes(b.slot)) return json({ error: "اختار المكان واليوم والميعاد" });
      if (!String(b.name || "").trim() || phone(b.phone).length < 10) return json({ error: "اكتب اسم وتليفون اللي هيسلّم المندوب" });
      if (!(n >= 1 && n <= 1000)) return json({ error: "عدد الشحنات غلط" });
      const r = await bosta("POST", "/pickups", {
        businessLocationId: String(b.location), scheduledDate: b.date, scheduledTimeSlot: b.slot,
        contactPerson: { name: String(b.name).trim().slice(0, 80), phone: phone(b.phone) },
        numberOfParcels: n, notes: String(b.notes || "").slice(0, 300) || undefined,
      });
      if (!r.ok) return json({ error: "بوسطة رفضت طلب المندوب: " + (r.d?.message || r.status) });
      const d = r.d?.data ?? r.d ?? {};
      return json({ data: { id: d._id || d.id || null, no: d.puid || d.pickupId || d._id || null } });
    }
    // نسبة استلام العميل عند بوسطة كلها (نفس اللي بيظهر في لوحة بوسطة وإنت بتعمل شحنة)
    if (b.action === "rank") {
      const list = [...new Set((b.phones || []).map(phone).filter((x) => /^01\d{9}$/.test(x)))].slice(0, 40);
      const out = [];
      for (let i = 0; i < list.length; i += 5) {
        out.push(...await Promise.all(list.slice(i, i + 5).map(async (p) => {
          const r = await bosta("GET", `/consignee/ranking?phone=${encodeURIComponent(p)}&includeRejectedDeliveries=true`);
          if (!r.ok) return { phone: p, error: r.d?.message || String(r.status) };
          const d = r.d?.data ?? r.d ?? {}, k = d.consigneRanking ?? d.consigneeRanking ?? d.ranking ?? d;
          const rate = k?.deliverySuccessRate ?? k?.successRate ?? null;
          const num = (x) => (x == null || x === "" || isNaN(+x) ? null : +x);
          return { phone: p, rate: num(rate), level: k?.level ?? k?.rank ?? k?.consigneeRatingLevel ?? null,
            total: num(k?.totalDeliveries ?? k?.total ?? k?.numberOfDeliveries ?? k?.totalOrders),
            keys: b.debug ? JSON.stringify(r.d).slice(0, 600) : undefined };
        })));
      }
      return json({ data: out });
    }
    return json({ error: "unknown action" }, 400);
  } catch (e) {
    console.error(e);
    return json({ error: "حصل عطل في الربط مع بوسطة، جرّب تاني" }, 500);
  }
});
