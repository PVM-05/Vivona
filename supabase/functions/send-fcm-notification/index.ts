// Supabase Edge Function: send-fcm-notification
// Nhiệm vụ: Lắng nghe Database Webhook khi có bản ghi mới trong bảng `public.notifications`
// Truy vấn FCM token của người nhận từ `public.user_fcm_tokens` và gửi Push Notification qua Firebase HTTP v1 API.

import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient, SupabaseClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

const OAUTH_CACHE_TTL_MS = 50 * 60 * 1000; // 50 phút (token Google sống 60 phút)
const FETCH_TIMEOUT_MS = 8000;

let cachedSupabase: SupabaseClient | null = null;
let cachedSupabaseKey = "";
let cachedPrivateKeyPem = "";
let cachedRsaKey: CryptoKey | null = null;
let cachedAccessToken: string | null = null;
let cachedAccessTokenExpiresAt = 0;
let inFlightTokenPromise: Promise<string> | null = null;

function getServiceSupabaseClient(url: string, serviceKey: string): SupabaseClient {
  const cacheKey = `${url}:${serviceKey}`;
  if (!cachedSupabase || cachedSupabaseKey !== cacheKey) {
    cachedSupabase = createClient(url, serviceKey);
    cachedSupabaseKey = cacheKey;
  }
  return cachedSupabase;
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
async function getCachedGoogleAccessToken(clientEmail: string, privateKeyPem: string): Promise<string> {
  const nowMs = Date.now();
  if (cachedAccessToken && nowMs < cachedAccessTokenExpiresAt) {
    return cachedAccessToken;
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
    cachedAccessToken = tokenJson.access_token;
    cachedAccessTokenExpiresAt = Date.now() + OAUTH_CACHE_TTL_MS;
    return tokenJson.access_token as string;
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
    const payload = await req.json();
    const notification = payload.record; // Dữ liệu bản ghi mới từ webhook bảng notifications

    if (!notification || !notification.user_id) {
      return new Response(JSON.stringify({ message: "No recipient user_id found" }), {
        status: 200,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
    const supabaseServiceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
    const supabase = getServiceSupabaseClient(supabaseUrl, supabaseServiceKey);

    // Xác thực nguồn gọi an toàn: Service Role, Webhook Secret hoặc đọc bản ghi xác thực từ CSDL
    const authHeader = req.headers.get("Authorization");
    const webhookSecret = req.headers.get("x-webhook-secret");
    const expectedSecret = Deno.env.get("FCM_WEBHOOK_SECRET");
    const isServiceRole = Boolean(supabaseServiceKey && authHeader === `Bearer ${supabaseServiceKey}`);
    const isSecretMatch = Boolean(expectedSecret && webhookSecret === expectedSecret);

    // Luôn lấy nội dung thực tế từ CSDL (không bao giờ tin title/body từ request bên ngoài)
    let authoritativeNotif = notification;
    let tokens: Array<{ token: string }> | null = null;
    let tokenError: unknown = null;

    const tokensQuery = supabase
      .from("user_fcm_tokens")
      .select("token")
      .eq("user_id", notification.user_id)
      .limit(20);

    if (!isServiceRole && !isSecretMatch) {
      if (!notification.id) {
        return new Response(JSON.stringify({ error: "Unauthorized: Missing notification verification" }), {
          status: 401,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }
      // Chạy song song kiểm tra chéo thông báo & lấy danh sách FCM token của user
      const fiveMinutesAgo = new Date(Date.now() - 5 * 60 * 1000).toISOString();
      const [verifyRes, tokenRes] = await Promise.all([
        supabase
          .from("notifications")
          .select("id, user_id, title, body, type, created_at, is_read")
          .eq("id", notification.id)
          .eq("user_id", notification.user_id)
          .eq("is_read", false)
          .gte("created_at", fiveMinutesAgo)
          .maybeSingle(),
        tokensQuery,
      ]);

      if (verifyRes.error || !verifyRes.data) {
        return new Response(JSON.stringify({ error: "Forbidden: Notification record invalid, expired, or recipient mismatch" }), {
          status: 403,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }
      authoritativeNotif = verifyRes.data;
      tokens = tokenRes.data;
      tokenError = tokenRes.error;
    } else {
      const tokenRes = await tokensQuery;
      tokens = tokenRes.data;
      tokenError = tokenRes.error;
    }

    if (tokenError || !tokens || tokens.length === 0) {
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

    // 3. Lấy Google OAuth 2.0 Access Token (đã cache 50 phút)
    const accessToken = await getCachedGoogleAccessToken(credentials.clientEmail, credentials.privateKey);

    // 4. Gửi thông báo đến từng thiết bị qua Firebase Cloud Messaging HTTP v1 API
    const fcmEndpoint = `https://fcm.googleapis.com/v1/projects/${credentials.projectId}/messages:send`;
    const staleTokens: string[] = [];
    
    const sendResults = await Promise.all(
      tokens.map(async ({ token }) => {
        try {
          const response = await fetch(fcmEndpoint, {
            method: "POST",
            headers: {
              "Content-Type": "application/json",
              "Authorization": `Bearer ${accessToken}`,
            },
            body: JSON.stringify({
              message: {
                token: token,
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
            if (response.status === 404 || resText.includes("UNREGISTERED") || resText.includes("NOT_FOUND")) {
              staleTokens.push(token);
            }
            return false;
          }

          return true;
        } catch (_) {
          return false;
        }
      })
    );

    // Dọn hàng loạt các FCM token hết hạn trong 1 câu truy vấn duy nhất
    if (staleTokens.length > 0) {
      await supabase.from("user_fcm_tokens").delete().in("token", staleTokens);
    }

    const successCount = sendResults.filter(Boolean).length;
    const isSuccess = successCount > 0;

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
  } catch (error) {
    return new Response(JSON.stringify({ error: (error as Error).message }), {
      status: 500,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
});
