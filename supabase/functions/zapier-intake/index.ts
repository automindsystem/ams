import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

Deno.serve(async (req) => {
  // Quick test endpoint - return immediately, no processing
  const url = new URL(req.url);
  if (url.searchParams.get("ping") === "1") {
    return new Response("pong", { status: 200 });
  }

  try {
    // Get environment variables
    const SUPABASE_URL = Deno.env.get("SUPABASE_URL");
    const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");

    if (!SUPABASE_URL || !SUPABASE_SERVICE_ROLE_KEY) {
      console.error("[zapier-intake] Missing required environment variables");
      return new Response("Internal Server Error", { status: 500 });
    }

    // Use Supabase standard authentication (anon key)
    const authHeader = req.headers.get("Authorization");
    if (!authHeader || !authHeader.startsWith("Bearer ")) {
      console.error("[zapier-intake] Missing or invalid Authorization header");
      return new Response("Unauthorized", { status: 401 });
    }
    
    // Extract the token (remove "Bearer " prefix)
    const token = authHeader.replace("Bearer ", "");
    
    // Log token details for debugging
    console.log("[zapier-intake] Token received:", {
      tokenLength: token.length,
      hasBearerPrefix: authHeader.startsWith("Bearer "),
      tokenPrefix: token.substring(0, 10) + "..."
    });
    
    // Accept any reasonable token length (Zapier might send different formats)
    if (!token || token.length < 10) {
      console.error("[zapier-intake] Token too short");
      return new Response("Unauthorized", { status: 401 });
    }

    // Parse the payload from Zapier
    const payload = await req.json().catch(() => ({}));
    console.log("[zapier-intake] Received payload:", {
      hasFormData: !!payload.form_data,
      hasProcessedAt: !!payload.processed_at,
      payloadKeys: Object.keys(payload)
    });

    // Extract form data (Zapier will send this in the format we want)
    const formData = payload.form_data || payload;
    const answers = formData.answers || [];
    const hidden = formData.hidden || {};

    // Extract fields using the same logic as your Typeform function
    const fullName = extractText(answers, "full_name") || extractText(answers, "full name");
    const mainGoal = extractText(answers, "main_goal") || extractText(answers, "main goal");
    const aiAvatarConsent = extractBoolean(answers, "ai_avatar");
    const postsPerWeek = extractInt(extractText(answers, "posts_per_week"));
    const videoTypes = extractMulti(answers, "video_types").slice(0, 3);
    const platforms = normalizePlatforms(extractMulti(answers, "platforms"));
    const email = extractText(answers, "email") || hidden.email;
    const brandName = extractText(answers, "brand_name") || extractText(answers, "business") || extractText(answers, "company");
    const phone = extractText(answers, "phone") || extractText(answers, "phone number");
    const website = extractText(answers, "website");

    // Validate required fields
    if (!email) {
      console.error("[zapier-intake] Missing required email field");
      return new Response("Missing email field", { status: 400 });
    }

    const preferences = {
      main_goal: mainGoal,
      ai_avatar_consent: aiAvatarConsent,
      posts_per_week: postsPerWeek,
      video_types: videoTypes,
      platforms,
      contact: { full_name: fullName, email, phone, brand_name: brandName, website },
    };

    // Create Supabase client
    const supabase = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, {
      auth: { persistSession: false },
    });

    // Generate a unique response ID (Zapier handles idempotency)
    const responseId = payload.response_id || payload.token || `zapier-${Date.now()}-${Math.random().toString(36).substr(2, 9)}`;
    const orgId = hidden.org_id || payload.org_id || req.headers.get("X-Org-Id");

    // Insert into onboarding_intake
    const { data: intakeData, error: intakeError } = await supabase
      .from("onboarding_intake")
      .insert({
        response_id: responseId,
        source: "zapier",
        form_id: formData.form_id || payload.form_id,
        form_title: payload.form_title || formData.definition?.title,
        email,
        full_name: fullName,
        company: brandName,
        phone,
        website,
        org_id: orgId,
        fields: preferences,
        raw: payload,
      })
      .select("id")
      .single();

    if (intakeError) {
      console.error("[zapier-intake] Database insert error:", intakeError);
      return new Response("Database error", { status: 500 });
    }

    // Optional: Create client and onboarding steps (same logic as Typeform)
    let clientId = null;
    if (orgId && brandName) {
      // Find existing client or create new one
      const { data: foundClient } = await supabase
        .from("clients")
        .select("id, brand_kit")
        .eq("org_id", orgId)
        .eq("display_name", brandName)
        .limit(1);

      if (foundClient && foundClient.length) {
        clientId = foundClient[0].id;
        // Update existing client
        await supabase
          .from("clients")
          .update({ brand_kit: { ...(foundClient[0].brand_kit || {}), onboarding: preferences } })
          .eq("id", clientId);
      } else {
        // Create new client
        const { data: newClient } = await supabase
          .from("clients")
          .insert({
            org_id: orgId,
            display_name: brandName,
            timezone: "America/New_York",
            brand_kit: { onboarding: preferences },
          })
          .select("id")
          .single();
        clientId = newClient?.id || null;
      }

      // Create onboarding steps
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

      await supabase
        .from("onboarding_steps")
        .upsert(steps, { onConflict: "org_id,code" });
    }

    console.log("[zapier-intake] Successfully processed intake:", {
      intakeId: intakeData?.id,
      clientId,
      email,
      brandName
    });

    // Return success response
    return new Response(JSON.stringify({
      success: true,
      intake_id: intakeData?.id,
      client_id: clientId,
      message: "Intake processed successfully"
    }), {
      status: 200,
      headers: { "Content-Type": "application/json" }
    });

  } catch (error) {
    console.error("[zapier-intake] Error:", error);
    return new Response("Internal Server Error", { status: 500 });
  }
});

// Helper functions (same as your Typeform function)
function extractText(answers: any[], key: string): string | null {
  const answer = answers.find(a => 
    a.field?.ref?.toLowerCase().includes(key.toLowerCase()) ||
    a.field?.label?.toLowerCase().includes(key.toLowerCase())
  );
  if (!answer) return null;
  
  if (answer.type === "text") return answer.text || null;
  if (answer.type === "email") return answer.email || null;
  if (answer.type === "phone_number") return answer.phone_number || null;
  if (answer.type === "url") return answer.url || null;
  if (answer.type === "choice") return answer.choice?.label || null;
  return answer[answer.type] || answer.text || null;
}

function extractBoolean(answers: any[], key: string): boolean | null {
  const answer = answers.find(a => 
    a.field?.ref?.toLowerCase().includes(key.toLowerCase()) ||
    a.field?.label?.toLowerCase().includes(key.toLowerCase())
  );
  if (!answer) return null;
  
  if (answer.type === "boolean") return Boolean(answer.boolean);
  const val = (answer.choice?.label || answer.text || "").toLowerCase();
  if (["yes", "y", "true", "1"].includes(val)) return true;
  if (["no", "n", "false", "0"].includes(val)) return false;
  return null;
}

function extractMulti(answers: any[], key: string): string[] {
  const answer = answers.find(a => 
    a.field?.ref?.toLowerCase().includes(key.toLowerCase()) ||
    a.field?.label?.toLowerCase().includes(key.toLowerCase())
  );
  if (!answer) return [];
  
  if (answer.type === "choices") return answer.choices?.labels || [];
  const str = answer.text || "";
  return str ? str.split(",").map(s => s.trim()).filter(Boolean) : [];
}

function extractInt(str: string | null, fallback: number | null = null): number | null {
  if (!str) return fallback;
  const m = String(str).match(/\d+/);
  return m ? parseInt(m[0], 10) : fallback;
}

function normalizePlatforms(list: string[]): string[] {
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
    const key = raw.toLowerCase();
    const k = Object.keys(map).find((k) => key.includes(k));
    out.add(k ? map[k] : raw);
  }
  return [...out];
}
