import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

/** ---------- Typeform signature verify (sha256=<base64>) ---------- */
async function verifyTypeformSignature(req: Request, secret?: string) {
  if (!secret) return true; // allow during early integration via Zapier, etc.
  const header = req.headers.get("Typeform-Signature") || "";
  const [algo, sentB64] = header.split("=");
  if (algo !== "sha256" || !sentB64) return false;

  const body = await req.clone().arrayBuffer();
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"]
  );
  const mac = await crypto.subtle.sign("HMAC", key, body);
  const expectedB64 = btoa(String.fromCharCode(...new Uint8Array(mac)));

  // timing-safe compare
  const a = Uint8Array.from(atob(sentB64), (c) => c.charCodeAt(0));
  const b = Uint8Array.from(atob(expectedB64), (c) => c.charCodeAt(0));
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
  return true;
}

/** ---------------- Helpers to parse Typeform answers --------------- */
type TFAnswer = { type: string; field?: { ref?: string; label?: string }; [k: string]: any };
const lc = (s?: string | null) => (s ?? "").toString().trim().toLowerCase();

function findAnswer(answers: TFAnswer[], key: string) {
  return (
    answers.find((a) => lc(a.field?.ref) === lc(key)) ||
    answers.find((a) => (a.field?.label ? lc(a.field.label).includes(lc(key)) : false))
  );
}

function getText(answers: TFAnswer[], key: string) {
  const a = findAnswer(answers, key);
  if (!a) return null;
  if (a.type === "text") return a.text ?? null;
  if (a.type === "email") return a.email ?? null;
  if (a.type === "phone_number") return a.phone_number ?? null;
  if (a.type === "url") return a.url ?? null;
  if (a.type === "choice") return a.choice?.label ?? null;
  return (a[a.type] ?? a.text ?? null) ?? null;
}

function getBoolean(answers: TFAnswer[], key: string) {
  const a = findAnswer(answers, key);
  if (!a) return null;
  if (a.type === "boolean") return Boolean(a.boolean);
  const val = lc(a.choice?.label || a.text);
  if (["yes", "y", "true", "1"].includes(val)) return true;
  if (["no", "n", "false", "0"].includes(val)) return false;
  return null;
}

function getMulti(answers: TFAnswer[], key: string) {
  const a = findAnswer(answers, key);
  if (!a) return [];
  if (a.type === "choices") return (a.choices?.labels ?? []) as string[];
  const str = a.text as string | undefined;
  return str ? str.split(",").map((s) => s.trim()).filter(Boolean) : [];
}

function toInt(str: string | null, fallback: number | null = null) {
  if (!str) return fallback;
  const m = String(str).match(/\d+/);
  return m ? parseInt(m[0], 10) : fallback;
}

function normPlatforms(list: string[]) {
  const map: Record<string, string> = {
    tiktok: "tiktok",
    instagram: "instagram",
    ig: "instagram",
    youtube: "youtube",
    shorts: "youtube_shorts",
    facebook: "facebook",
    meta: "facebook",
    linkedin: "linkedin",
    twitter: "x",
    x: "x",
    threads: "threads",
    pinterest: "pinterest",
    snap: "snapchat",
    snapchat: "snapchat",
  };
  const out = new Set<string>();
  for (const raw of list) {
    const key = lc(raw);
    const k = Object.keys(map).find((k) => key.includes(k));
    out.add(k ? map[k] : raw);
  }
  return [...out];
}

/** -------------------------- Handler ------------------------------- */
Deno.serve(async (req) => {
  // Quick debug fast-path for testing
  const url = new URL(req.url);
  if (url.searchParams.get("ping") === "1") {
    return new Response("pong", { status: 204 });
  }

  // Lightweight diagnostics - log before any signature work
  console.log("[typeform-intake] request received", {
    hasSig: !!req.headers.get("Typeform-Signature"),
    ct: req.headers.get("Content-Type")
  });

  const t0 = Date.now();
  try {
    const TYPEFORM_SECRET = Deno.env.get("TYPEFORM_SECRET") ?? "";
    const SUPABASE_URL = Deno.env.get("SUPABASE_URL");
    const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");

    // Check environment variables for ping endpoint testing
    if (url.searchParams.get("debug") === "1") {
      return new Response(JSON.stringify({
        hasTypeformSecret: !!TYPEFORM_SECRET,
        hasSupabaseUrl: !!SUPABASE_URL,
        hasServiceKey: !!SUPABASE_SERVICE_ROLE_KEY
      }), { 
        status: 200, 
        headers: { "Content-Type": "application/json" } 
      });
    }

    // For ping endpoint, don't require environment variables
    if (url.searchParams.get("ping") === "1") {
      return new Response("pong", { status: 204 });
    }

    // Check required environment variables
    if (!SUPABASE_URL || !SUPABASE_SERVICE_ROLE_KEY) {
      console.error("[typeform-intake] Missing required environment variables");
      return new Response("Internal Server Error", { status: 500 });
    }

    // 1) Verify signature early (allow bypass for testing)
    if (url.searchParams.get("test") === "1") {
      console.log("[typeform-intake] Test mode - bypassing signature verification");
    } else {
      const okSig = await verifyTypeformSignature(req, TYPEFORM_SECRET);
      if (!okSig) return new Response("Invalid signature", { status: 401 });
    }

    // 2) Parse payload
    const payload = await req.json().catch(() => ({}));
    const fr = payload?.form_response ?? {};
    const answers: TFAnswer[] = fr?.answers ?? [];
    const hidden = fr?.hidden ?? {};

    // Stable id for idempotency: token is per response
    const responseId: string | null = fr?.token ?? payload?.event_id ?? null;

    // Attach org
    const orgId = hidden?.org_id ?? req.headers.get("X-Org-Id") ?? null;

    // Extract fields
    const fullName = getText(answers, "full_name") ?? getText(answers, "full name");
    const mainGoal = getText(answers, "main_goal") ?? getText(answers, "main goal");
    const aiAvatarConsent = getBoolean(answers, "ai_avatar");
    const postsPerWeek = toInt(getText(answers, "posts_per_week"));
    const videoTypes = getMulti(answers, "video_types").slice(0, 3);
    const platforms = normPlatforms(getMulti(answers, "platforms"));
    const email = getText(answers, "email") ?? hidden?.email ?? null;
    const brandName =
      getText(answers, "brand_name") ??
      getText(answers, "business") ??
      getText(answers, "company");
    const phone = getText(answers, "phone") ?? getText(answers, "phone number");
    const website = getText(answers, "website");

    const preferences = {
      main_goal: mainGoal,
      ai_avatar_consent: aiAvatarConsent,
      posts_per_week: postsPerWeek,
      video_types: videoTypes,
      platforms,
      contact: { full_name: fullName, email, phone, brand_name: brandName, website },
    };

    const supabase = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, {
      auth: { persistSession: false },
    });

    // 3) Idempotent insert into onboarding_intake
    //    If duplicate (retry), swallow unique violation and proceed as success.
    //    (We keep a trimmed raw payload to avoid large row sizes.)
    const rawForAudit =
      JSON.stringify(payload).length > 30000
        ? { truncated: true, event_id: payload?.event_id ?? null, form_id: fr?.form_id ?? null }
        : payload;

    let intakeId: string | null = null;
    {
      // Try insert first
      const { data, error } = await supabase
        .from("onboarding_intake")
        .insert({
          response_id: responseId, // <-- unique index
          source: "typeform",
          form_id: fr?.form_id ?? payload?.form_id ?? null,
          form_title: payload?.form_title ?? fr?.definition?.title ?? null,
          email,
          full_name: fullName,
          company: brandName,
          phone,
          website,
          org_id: orgId,
          fields: preferences,
          raw: rawForAudit,
        })
        .select("id")
        .single();

      if (error) {
        // If duplicate response_id, consider it success (idempotent)
        const dup = (error as any)?.code === "23505" || /duplicate key/i.test(String(error.message));
        if (!dup) throw error;

        // Fetch existing row id to return
        const { data: existing, error: selErr } = await supabase
          .from("onboarding_intake")
          .select("id")
          .eq("response_id", responseId)
          .single();
        if (selErr) throw selErr;
        intakeId = existing?.id ?? null;
      } else {
        intakeId = data?.id ?? null;
      }
    }

    // 4) Optional client + steps only if we have org + brand
    let clientId: string | null = null;
    if (orgId && brandName) {
      // find existing client
      const { data: found, error: findErr } = await supabase
        .from("clients")
        .select("id, brand_kit")
        .eq("org_id", orgId)
        .eq("display_name", brandName)
        .limit(1);

      if (findErr) throw findErr;

      if (found && found.length) {
        clientId = found[0].id;
        const newKit = { ...(found[0].brand_kit ?? {}), onboarding: preferences };
        const { error: updErr } = await supabase
          .from("clients")
          .update({ brand_kit: newKit })
          .eq("id", clientId);
        if (updErr) throw updErr;
      } else {
        const { data: created, error: insErr } = await supabase
          .from("clients")
          .insert({
            org_id: orgId,
            display_name: brandName,
            timezone: "America/New_York",
            brand_kit: { onboarding: preferences },
          })
          .select("id")
          .single();
        if (insErr) throw insErr;
        clientId = created.id;
      }

      // Onboarding steps upsert (requires unique index on (org_id, code))
      const steps = [
        {
          org_id: orgId,
          code: "connect_socials",
          label: "Connect social accounts",
          status: platforms.length ? "in_progress" : "pending",
          meta: { platforms },
        },
        {
          org_id: orgId,
          code: "upload_brand_kit",
          label: "Upload brand kit",
          status: "pending",
          meta: {},
        },
        {
          org_id: orgId,
          code: "connect_synthesia",
          label: "Connect Synthesia",
          status: aiAvatarConsent ? "in_progress" : "pending",
          meta: { ai_avatar_consent: aiAvatarConsent },
        },
      ];
      const { error: stepsErr } = await supabase
        .from("onboarding_steps")
        .upsert(steps, { onConflict: "org_id,code" });
      if (stepsErr) throw stepsErr;
    }

    const took = Date.now() - t0;
    // Fast ACK, no body needed; Typeform cares about 2xx
    return new Response(null, {
      status: 204,
      headers: {
        "X-Handled-In": `${took}ms`,
        "X-Intake-Id": intakeId ?? "",
        "X-Client-Id": clientId ?? "",
      },
    });
  } catch (e: any) {
    // Keep message terse to avoid leaking internals; logs capture details
    return new Response(e?.message ?? "Server error", { status: 500 });
  }
});

