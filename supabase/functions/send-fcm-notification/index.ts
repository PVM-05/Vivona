// Supabase Edge Function: send-fcm-notification
// Nhiệm vụ: Lắng nghe Database Webhook khi có bản ghi mới trong bảng `public.notifications`
// Truy vấn FCM token của người nhận từ `public.user_fcm_tokens` và gửi Push Notification qua Firebase HTTP v1 API.

import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient, SupabaseClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": Deno.env.get("ALLOWED_ORIGIN") || "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

const DEFAULT_OAUTH_CACHE_TTL_MS = 50 * 60 * 1000;
const FETCH_TIMEOUT_MS = 8000;

let cachedSupabase: SupabaseClient | null = null;
let cachedSupabaseKey = "";
let cachedPrivateKeyPem = "";
let cachedRsaKey: CryptoKey | null = null;
let cachedAccessToken: string | null = null;
let cachedTokenClientEmail = "";
let cachedAccessTokenExpiresAt = 0;
let inFlightTokenPromise: Promise<string> | null = null;

function getServiceSupabaseClient(url: string, serviceKey: string): SupabaseClient {
  const cacheKey = `${url}:${serviceKey}`;
  if (!cachedSupabase || cachedSupabaseKey !== cacheKey) {
    cachedSupabase = createClient(url, serviceKey, {
      global: {
        fetch: (input, init) =>
          fetch(input, {
            ...init,
            signal: init?.signal ?? AbortSignal.timeout(FETCH_TIMEOUT_MS),
          }),
      },
    });
    cachedSupabaseKey = cacheKey;
  }
  return cachedSupabase;
}

async function constantTimeDigestEqual(a: string, b: string): Promise<boolean> {
  if (!a || !b) return false;
  const enc = new TextEncoder();
  const [da, db] = await Promise.all([
    crypto.subtle.digest("SHA-256", enc.encode(a)),
    crypto.subtle.digest("SHA-256", enc.encode(b)),
  ]);
  const ba = new Uint8Array(da);
  const bb = new Uint8Array(db);
  let diff = 0;
  for (let i = 0; i < ba.length; i++) {
    diff |= ba[i] ^ bb[i];
  }
  return diff === 0;
}

async function getImportedRsaKey(privateKeyPem: string): Promise<CryptoKey> {
  if (cachedRsaKey && cachedPrivateKeyPem === privateKeyPem) {
    return cachedRsaKey;
  }
  const keyData = pemToBinary(privateKeyPem);
  const cryptoKey = await crypto.subtle.importKey(
    "pkcs8",
    keyData.buffer,
    {
      name: "RSASSA-PKCS1-v1_5",
      hash: { name: "SHA-256" },
    },
    false,
    ["sign"]
  );
  cachedPrivateKeyPem = privateKeyPem;
  cachedRsaKey = cryptoKey;
  return cryptoKey;
}

/**
 * Mã hóa dữ liệu sang dạng Base64URL
 */
function base64UrlEncode(data: Uint8Array | string): string {
  const uint8 = typeof data === "string" ? new TextEncoder().encode(data) : data;
  let binary = "";
  for (let i = 0; i < uint8.length; i++) {
    binary += String.fromCharCode(uint8[i]);
  }
  return btoa(binary)
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
}

/**
 * Chuyển chuỗi PEM PKCS#8 private key sang mảng nhị phân Uint8Array
 */
function pemToBinary(pem: string): Uint8Array {
  const cleanPem = pem
    .replace(/-----BEGIN[ A-Z0-9_-]+-----/g, "")
    .replace(/-----END[ A-Z0-9_-]+-----/g, "")
    .replace(/\s+/g, "");
  const raw = atob(cleanPem);
  const buf = new Uint8Array(raw.length);
  for (let i = 0; i < raw.length; i++) {
    buf[i] = raw.charCodeAt(i);
  }
  return buf;
}

/**
 * Sinh hoặc tái sử dụng Google OAuth 2.0 Access Token (cache 50 phút + gộp request trùng)
 */
async function getCachedGoogleAccessToken(
  clientEmail: string,
  privateKeyPem: string,
  forceRefresh = false
): Promise<string> {
  const nowMs = Date.now();
  if (
    !forceRefresh &&
    cachedAccessToken &&
    cachedTokenClientEmail === clientEmail &&
    nowMs < cachedAccessTokenExpiresAt
  ) {
    return cachedAccessToken;
  }
  if (forceRefresh && cachedTokenClientEmail === clientEmail) {
    cachedAccessToken = null;
    cachedAccessTokenExpiresAt = 0;
  }
  if (inFlightTokenPromise) {
    return await inFlightTokenPromise;
  }

  inFlightTokenPromise = (async () => {
    const now = Math.floor(Date.now() / 1000);
    const header = { alg: "RS256", typ: "JWT" };
    const claimSet = {
      iss: clientEmail,
      scope: "https://www.googleapis.com/auth/firebase.messaging",
      aud: "https://oauth2.googleapis.com/token",
      exp: now + 3600,
      iat: now,
    };

    const encodedHeader = base64UrlEncode(JSON.stringify(header));
    const encodedClaimSet = base64UrlEncode(JSON.stringify(claimSet));
    const unsignedToken = `${encodedHeader}.${encodedClaimSet}`;

    const cryptoKey = await getImportedRsaKey(privateKeyPem);
    const signature = await crypto.subtle.sign(
      "RSASSA-PKCS1-v1_5",
      cryptoKey,
      new TextEncoder().encode(unsignedToken)
    );

    const encodedSignature = base64UrlEncode(new Uint8Array(signature));
    const jwt = `${unsignedToken}.${encodedSignature}`;

    // Đổi JWT lấy Access Token từ Google OAuth 2.0 (có timeout 8s)
    const tokenRes = await fetch("https://oauth2.googleapis.com/token", {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
        assertion: jwt,
      }),
      signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
    });

    if (!tokenRes.ok) {
      const errText = await tokenRes.text();
      throw new Error(`Google OAuth error (${tokenRes.status}): ${errText}`);
    }

    const tokenJson = await tokenRes.json();
    if (typeof tokenJson?.access_token !== "string" || tokenJson.access_token.length === 0) {
      throw new Error("Google OAuth response missing access_token");
    }
    const expiresInSec = Number(tokenJson.expires_in);
    const ttlMs = Number.isFinite(expiresInSec) && expiresInSec > 0
      ? Math.max(60, expiresInSec - 300) * 1000
      : DEFAULT_OAUTH_CACHE_TTL_MS;

    cachedAccessToken = tokenJson.access_token;
    cachedTokenClientEmail = clientEmail;
    cachedAccessTokenExpiresAt = Date.now() + ttlMs;
    return cachedAccessToken;
  })().finally(() => {
    inFlightTokenPromise = null;
  });

  return await inFlightTokenPromise;
}

/**
 * Trích xuất cấu hình Firebase Service Account từ biến môi trường
 */
function getFirebaseCredentials(): { projectId: string; clientEmail: string; privateKey: string } | null {
  const serviceAccountRaw = Deno.env.get("FIREBASE_SERVICE_ACCOUNT");
  if (serviceAccountRaw) {
    try {
      const sa = JSON.parse(serviceAccountRaw);
      if (sa.project_id && sa.client_email && sa.private_key) {
        return {
          projectId: sa.project_id,
          clientEmail: sa.client_email,
          privateKey: sa.private_key,
        };
      }
    } catch (_) {
      // Bỏ qua lỗi parse JSON để thử các biến môi trường đơn lẻ
    }
  }

  const projectId = Deno.env.get("FIREBASE_PROJECT_ID");
  const clientEmail = Deno.env.get("FIREBASE_CLIENT_EMAIL");
  const privateKey = Deno.env.get("FIREBASE_PRIVATE_KEY")?.replace(/\\n/g, "\n");

  if (projectId && clientEmail && privateKey) {
    return { projectId, clientEmail, privateKey };
  }

  return null;
}

serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  try {
    if (req.method !== "POST") {
      return new Response(JSON.stringify({ error: "Method not allowed" }), {
        status: 405,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
    const supabaseServiceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
    if (!supabaseUrl || !supabaseServiceKey) {
      console.error("[send-fcm-notification]: Missing SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY");
      return new Response(JSON.stringify({ error: "Lỗi cấu hình máy chủ" }), {
        status: 500,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // Bắt buộc xác thực từ DB Webhook / Backend TRƯỚC khi đọc payload
    const authHeader = req.headers.get("Authorization") || "";
    const webhookSecret = req.headers.get("x-webhook-secret") || "";
    const expectedSecret = Deno.env.get("FCM_WEBHOOK_SECRET") || "";
    const [isServiceRole, isSecretMatch] = await Promise.all([
      constantTimeDigestEqual(authHeader, `Bearer ${supabaseServiceKey}`),
      expectedSecret
        ? constantTimeDigestEqual(webhookSecret, expectedSecret)
        : Promise.resolve(false),
    ]);

    if (!isServiceRole && !isSecretMatch) {
      return new Response(JSON.stringify({ error: "Unauthorized: Invalid webhook credentials" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    let payload: Record<string, unknown>;
    try {
      const parsed = await req.json();
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
        return new Response(JSON.stringify({ error: "Invalid JSON payload" }), {
          status: 400,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }
      payload = parsed as Record<string, unknown>;
    } catch (_) {
      return new Response(JSON.stringify({ error: "Invalid JSON payload" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const notification = payload.record as Record<string, unknown> | undefined; // Dữ liệu bản ghi mới từ webhook bảng notifications
    if (!notification || typeof notification !== "object" || !notification.user_id) {
      return new Response(JSON.stringify({ message: "No recipient user_id found" }), {
        status: 200,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const supabase = getServiceSupabaseClient(supabaseUrl, supabaseServiceKey);
    let authoritativeNotif = notification;
    let claimedNotifId: string | null = null;
    const notifUserId = String(notification.user_id);

    const releaseClaim = async (): Promise<void> => {
      if (!claimedNotifId) return;
      const idToRelease = claimedNotifId;
      claimedNotifId = null;
      await supabase
        .from("notifications")
        .update({ pushed_at: null })
        .eq("id", idToRelease)
        .eq("user_id", notifUserId);
    };

    // Nếu có notification.id, claim nguyên tử pushed_at IS NULL để chống phát lại thông báo trùng
    if (notification.id) {
      const { data: claimedNotif, error: claimErr } = await supabase
        .from("notifications")
        .update({ pushed_at: new Date().toISOString() })
        .eq("id", notification.id)
        .eq("user_id", notifUserId)
        .is("pushed_at", null)
        .select("id, user_id, title, body, type, created_at")
        .maybeSingle();

      if (claimErr) {
        console.error("[send-fcm-notification claim error]:", claimErr);
        return new Response(JSON.stringify({ error: "Không thể xác minh thông báo" }), {
          status: 500,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }
      if (!claimedNotif) {
        return new Response(JSON.stringify({ success: true, message: "Notification already dispatched or not found", duplicate: true }), {
          status: 200,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }
      authoritativeNotif = claimedNotif;
      claimedNotifId = String(claimedNotif.id);
    }

    try {
    // Chỉ truy vấn FCM tokens sau khi đã xác thực & claim hợp lệ
    const { data: tokens, error: tokenError } = await supabase
      .from("user_fcm_tokens")
      .select("token")
      .eq("user_id", notifUserId)
      .order("updated_at", { ascending: false })
      .limit(20);

    if (tokenError) {
      await releaseClaim();
      console.error("[send-fcm-notification tokenError]:", tokenError);
      return new Response(JSON.stringify({ error: "Không thể truy vấn FCM token, thử lại sau" }), {
        status: 503,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    if (!tokens || tokens.length === 0) {
      return new Response(JSON.stringify({ message: "No FCM tokens registered for user" }), {
        status: 200,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // 2. Lấy thông tin xác thực Firebase Service Account
    const credentials = getFirebaseCredentials();
    if (!credentials) {
      return new Response(JSON.stringify({ 
        message: "Firebase Service Account not configured. Notification saved to database for in-app display.",
        inAppOnly: true 
      }), {
        status: 200,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // 3. Lấy Google OAuth 2.0 Access Token (cache theo TTL Google & tự làm mới nếu gặp 401)
    let accessToken = await getCachedGoogleAccessToken(credentials.clientEmail, credentials.privateKey);

    // 4. Gửi thông báo đến từng thiết bị qua Firebase Cloud Messaging HTTP v1 API
    const fcmEndpoint = `https://fcm.googleapis.com/v1/projects/${credentials.projectId}/messages:send`;
    const staleTokens: string[] = [];

    const sendToDevice = async (token: string, bearer: string): Promise<{ ok: boolean; status: number }> => {
      const response = await fetch(fcmEndpoint, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "Authorization": `Bearer ${bearer}`,
        },
        body: JSON.stringify({
          message: {
            token,
            notification: {
              title: authoritativeNotif.title || "Thông báo mới",
              body: authoritativeNotif.body || authoritativeNotif.content || "",
            },
            data: {
              notification_id: String(authoritativeNotif.id ?? ""),
              type: String(authoritativeNotif.type ?? "general"),
              created_at: String(authoritativeNotif.created_at ?? ""),
            },
          },
        }),
        signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
      });

      if (!response.ok) {
        const resText = await response.text();
        let isUnregistered = false;
        try {
          const errJson = JSON.parse(resText);
          const details = errJson?.error?.details;
          if (Array.isArray(details)) {
            isUnregistered = details.some((d: { errorCode?: string }) => d?.errorCode === "UNREGISTERED");
          }
        } catch (_) {
          isUnregistered = false;
        }
        if (isUnregistered) {
          staleTokens.push(token);
        } else if (response.status !== 401) {
          console.error(`[FCM delivery error] status=${response.status}`);
        }
        return { ok: false, status: response.status };
      }

      return { ok: true, status: response.status };
    };

    const sendResults = await Promise.all(
      tokens.map(async ({ token }) => {
        try {
          const usedToken = accessToken;
          let result = await sendToDevice(token, usedToken);
          if (!result.ok && result.status === 401) {
            if (cachedAccessToken === usedToken) {
              accessToken = await getCachedGoogleAccessToken(
                credentials.clientEmail,
                credentials.privateKey,
                true
              );
            } else {
              accessToken = await getCachedGoogleAccessToken(
                credentials.clientEmail,
                credentials.privateKey
              );
            }
            result = await sendToDevice(token, accessToken);
          }
          return result.ok;
        } catch (err) {
          console.error("[FCM request failed]:", (err as Error).message);
          return false;
        }
      })
    );

    // Dọn chỉ các token thực sự UNREGISTERED thuộc đúng user_id
    if (staleTokens.length > 0) {
      await supabase
        .from("user_fcm_tokens")
        .delete()
        .eq("user_id", notifUserId)
        .in("token", staleTokens);
    }

    const successCount = sendResults.filter(Boolean).length;
    const isSuccess = successCount > 0;
    if (!isSuccess) {
      await releaseClaim();
    }

    return new Response(JSON.stringify({ 
      success: isSuccess, 
      sentCount: successCount,
      totalTokens: tokens.length,
      message: isSuccess 
        ? `Successfully sent to ${successCount}/${tokens.length} devices` 
        : "Failed to deliver to any registered devices"
    }), {
      status: isSuccess ? 200 : 502,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
    } catch (deliveryErr) {
      await releaseClaim();
      throw deliveryErr;
    }
  } catch (error) {
    console.error("[send-fcm-notification exception]:", error);
    return new Response(JSON.stringify({ error: "Lỗi máy chủ nội bộ khi gửi thông báo đẩy" }), {
      status: 500,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
});
