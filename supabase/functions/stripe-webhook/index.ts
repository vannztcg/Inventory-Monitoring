// Inventory Monitoring – paiements Stripe (Supabase Edge Function « stripe-webhook »)
//
// Stripe envoie ici les événements de paiement ; la fonction vérifie la signature,
// puis passe l'événement à billing.stripe_apply() (supabase/plans.sql) qui met à jour
// le forfait du membre (members) et enregistre le paiement (payments).
//
// Réglages :
//   - Déployer avec « Verify JWT » DÉSACTIVÉ (Stripe n'envoie pas de jeton Supabase ;
//     la sécurité vient de la signature Stripe vérifiée ci-dessous).
//   - Secret à ajouter soi-même dans Supabase → Edge Functions → Secrets :
//       STRIPE_WEBHOOK_SECRET = whsec_… (Stripe → Developers → Webhooks → ton endpoint → Signing secret)
//   - SUPABASE_DB_URL est fourni automatiquement par Supabase.
//   - STRIPE_SECRET_KEY (déjà là pour create-checkout) sert aux récompenses de parrainage. La clé restreinte
//     doit avoir, en plus : Coupons (écriture), Subscriptions (écriture), Customers (écriture).
//
// Événements à cocher dans Stripe : checkout.session.completed, invoice.paid,
// customer.subscription.updated, customer.subscription.deleted.
import postgres from "npm:postgres@3.4.5";

// Espaces ou guillemets collés par erreur autour du secret : on les retire
const SECRET = (Deno.env.get("STRIPE_WEBHOOK_SECRET") ?? "").trim().replace(/^["']+|["']+$/g, "").trim();
const TOLERANCE = 300; // secondes
const clean = (v?: string | null) => (v || "").trim().replace(/^['"]|['"]$/g, "");
const KEY = clean(Deno.env.get("STRIPE_SECRET_KEY"));
const STRIPE_VERSION = "2026-10-28.endive";
const COUPON = "IM_PARRAINAGE_1M"; // 100 % de rabais sur UNE facture

const enc = new TextEncoder();
let sql: ReturnType<typeof postgres> | null = null;
const db = () => (sql ??= postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 1, idle_timeout: 20 }));

const hex = (b: ArrayBuffer) => [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, "0")).join("");
const same = (a: string, b: string) => {
  if (a.length !== b.length) return false;
  let r = 0;
  for (let i = 0; i < a.length; i++) r |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return r === 0;
};

// Renvoie "" si la signature est bonne, sinon la raison (jamais le secret)
export async function check(body: string, header: string, secret: string, now = Date.now() / 1000) {
  if (!secret.startsWith("whsec_")) return "secret_format";
  let t = "";
  const v1: string[] = [];
  for (const part of header.split(",")) {
    const i = part.indexOf("=");
    if (i < 0) continue;
    const k = part.slice(0, i).trim(), v = part.slice(i + 1).trim();
    if (k === "t") t = v;
    else if (k === "v1") v1.push(v);
  }
  if (!/^\d+$/.test(t) || !v1.length) return "no_signature_header";
  if (Math.abs(now - Number(t)) > TOLERANCE) return "timestamp_too_old";
  const key = await crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = hex(await crypto.subtle.sign("HMAC", key, enc.encode(`${t}.${body}`)));
  return v1.some((s) => same(s, sig)) ? "" : "mismatch";
}
export const verify = async (body: string, header: string, secret: string, now?: number) => (await check(body, header, secret, now)) === "";


// ───────────── Parrainage : appliquer les récompenses dans Stripe ─────────────
// Forfait mensuel : coupon 100 % « une fois » sur l'abonnement → la prochaine facture est à 0 $ (taxes comprises).
// Forfait annuel : crédit au solde du client égal à un mois du forfait mensuel, déduit au prochain renouvellement.
// Une seule récompense en attente à la fois par abonnement : la suivante s'applique après la prochaine facture.
type StripeErr = Error & { status?: number };
async function stripe(method: string, path: string, form?: Record<string, string>, idem?: string) {
  const h: Record<string, string> = { Authorization: `Bearer ${KEY}`, "Stripe-Version": STRIPE_VERSION };
  if (form) h["Content-Type"] = "application/x-www-form-urlencoded";
  if (idem) h["Idempotency-Key"] = idem;
  const r = await fetch("https://api.stripe.com/v1/" + path, { method, headers: h, body: form ? new URLSearchParams(form) : undefined });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) {
    const e: StripeErr = new Error(j?.error?.message || "stripe " + r.status);
    e.status = r.status;
    throw e;
  }
  return j;
}
async function ensureCoupon() {
  try {
    await stripe("GET", "coupons/" + COUPON);
  } catch (e) {
    if ((e as StripeErr).status !== 404) throw e;
    await stripe("POST", "coupons", { id: COUPON, percent_off: "100", duration: "once", name: "Parrainage : 1 mois gratuit" }, "coupon-" + COUPON);
  }
}
export async function applyRewards() {
  if (!KEY) return;
  const rows = await db()`
    select r.id, m.stripe_sub as sub, m.stripe_customer as cust, m.plan
    from public.ref_rewards r
    join auth.users u on u.id = r.referrer
    join public.members m on lower(m.email) = lower(u.email)
    where r.kind = 'credit' and r.applied_at is null and m.stripe_sub is not null
    order by r.id limit 10`;
  const busy = new Set<string>();
  for (const x of rows) {
    if (busy.has(x.sub)) continue;
    try {
      const s = await stripe("GET", `subscriptions/${x.sub}?expand[]=discounts`);
      if (!["active", "trialing", "past_due"].includes(s.status) || s.cancel_at_period_end) continue; // reste dans la console
      if (x.plan === "yearly") {
        const [p] = await db()`select (value->>'monthly')::numeric as m from public.app_settings where key = 'prices'`;
        const cents = Math.round(Number(p?.m || 7.99) * 100);
        await stripe("POST", `customers/${x.cust}/balance_transactions`,
          { amount: String(-cents), currency: (s.currency || "cad"), description: "Parrainage : crédit d’un mois" }, "ref-reward-" + x.id);
      } else {
        if (JSON.stringify(s.discounts || []).includes(COUPON)) { busy.add(x.sub); continue; }
        await ensureCoupon();
        const keep = (s.discounts || []).map((d: string | { id: string }) => (typeof d === "string" ? d : d.id));
        const form: Record<string, string> = {};
        keep.forEach((id: string, i: number) => (form[`discounts[${i}][discount]`] = id));
        form[`discounts[${keep.length}][coupon]`] = COUPON;
        await stripe("POST", "subscriptions/" + x.sub, form, "ref-reward-" + x.id);
      }
      busy.add(x.sub);
      await db()`update public.ref_rewards set applied_at = now() where id = ${x.id}`;
      console.log("parrainage appliqué", x.id);
    } catch (e) {
      console.error("parrainage", x.id, (e as Error).message); // reste « à appliquer » dans la console
    }
  }
}

const reply = (s: number, b: unknown) => new Response(JSON.stringify(b), { status: s, headers: { "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method !== "POST") return reply(405, { error: "method" });
  if (!SECRET) return reply(503, { error: "STRIPE_WEBHOOK_SECRET manquant" });
  if (Number(req.headers.get("Content-Length") ?? 0) > 512_000) return reply(413, { error: "too_large" });
  const body = await req.text();
  if (body.length > 512_000) return reply(413, { error: "too_large" });
  const why = await check(body, req.headers.get("Stripe-Signature") ?? "", SECRET);
  if (why) {
    console.warn("signature refusée :", why, "· longueur du secret :", SECRET.length);
    return reply(400, { error: "signature", why });
  }
  try {
    JSON.parse(body);
  } catch {
    return reply(400, { error: "json" });
  }
  try {
    // ::text d'abord : sinon le pilote encode le texte une 2e fois en JSON
    const [row] = await db()`select billing.stripe_apply(${body}::text::jsonb) as r`;
    const r = row?.r ?? null;
    if (r === "bad_event") {
      console.error("événement illisible");
      return reply(500, { error: "bad_event" });
    }
    try {
      // Paiement fait avec le renouvellement automatique désactivé
      const ev = JSON.parse(body), o = ev?.data?.object;
      if (ev?.type === "checkout.session.completed" && o?.metadata?.renew === "0" && o?.subscription && KEY) {
        await stripe("POST", "subscriptions/" + o.subscription, { cancel_at_period_end: "true" }, "norenew-" + o.subscription);
      }
    } catch (e) {
      console.error("renouvellement", (e as Error).message);
    }
    try {
      await applyRewards();
    } catch (e) {
      console.error("parrainage", e);
    }
    return reply(200, { ok: true, result: r });
  } catch (e) {
    // Erreur passagère ou événement arrivé trop tôt : code 500 pour que Stripe réessaie plus tard
    console.error(e);
    return reply(500, { error: "retry" });
  }
});
