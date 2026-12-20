// Supabase Edge Function: easyorder-webhook
// بيستقبل كل أوردر جديد من إيزي أوردر ويسجله في السيستم.
// 1) اعمل function بالاسم ده في Supabase، والصق الكود، واقفل "Verify JWT".
// 2) في إيزي أوردر: Public API > Webhooks > Create Webhook، وحط لينك الـ function.
// 3) الـ secret اللي هيطلعلك حطه في Supabase > Edge Functions > Secrets باسم EASYORDERS_SECRET.
const reply = (status, text) => new Response(text, { status });

Deno.serve(async (req) => {
  if (req.method !== "POST") return reply(405, "POST only");
  // إيزي أوردر بيعرض الكود بصيغة base64، وممكن يبعته بيها أو من غيرها
  const secret = (Deno.env.get("EASYORDERS_SECRET") || "").trim();
  const got = (req.headers.get("secret") || "").trim();
  const b64 = (t) => { try { return btoa(t); } catch { return ""; } };
  const unb64 = (t) => { try { return atob(t); } catch { return ""; } };
  if (!secret || !got || ![got, b64(got), unb64(got)].some((x) => x && (x === secret || x === unb64(secret)))) {
    console.error("bad secret", { got: got.length, saved: secret.length });
    return reply(401, "bad secret");
  }
  let o;
  try { o = await req.json(); } catch { return reply(400, "bad json"); }
  // تغيير حالة أوردر قديم مش أوردر جديد
  if (o?.event_type) return reply(200, "ignored");
  if (!o?.id || !Array.isArray(o.cart_items)) return reply(400, "not an order");

  const items = o.cart_items.map((i) => {
    const v = (i.variant?.variation_props ?? []).map((p) => p.variation_prop).filter(Boolean).join("، ");
    return `${i.quantity ?? 1} × ${i.product?.name ?? "منتج"}${v ? ` (${v})` : ""}`;
  }).join(" + ");

  const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const r = await fetch(`${Deno.env.get("SUPABASE_URL")}/rest/v1/rpc/ingest_order`, {
    method: "POST",
    headers: { "Content-Type": "application/json", apikey: key, Authorization: `Bearer ${key}` },
    body: JSON.stringify({
      p_ext: String(o.id), p_no: o.short_id ? String(o.short_id) : null,
      p_customer: o.full_name ?? "", p_phone: o.phone ?? "", p_city: o.government ?? "",
      p_address: o.address ?? "", p_amount: Number(o.total_cost) || null, p_items: items,
    }),
  });
  if (!r.ok) { console.error("ingest failed", r.status, await r.text()); return reply(500, "not saved"); }
  return reply(200, "ok");
});
