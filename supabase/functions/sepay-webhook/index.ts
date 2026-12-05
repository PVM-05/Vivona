// Supabase Edge Function: sepay-webhook
// Nhiệm vụ: Tiếp nhận Webhook thông báo biến động số dư ngân hàng 24/7 từ SePay (sepay.vn).
// Bảo mật: Thẩm định nghiêm ngặt API Key (Fail-Closed) trước khi chuyển tiếp vào RPC PostgreSQL.

import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient, SupabaseClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": Deno.env.get("ALLOWED_ORIGIN") || "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-sepay-key",
};

const RPC_TIMEOUT_MS = 10000;
let cachedSupabase: SupabaseClient | null = null;
let cachedSupabaseKey = "";

function getServiceSupabaseClient(url: string, serviceKey: string): SupabaseClient {
  const key = `${url}:${serviceKey}`;
  if (!cachedSupabase || cachedSupabaseKey !== key) {
    cachedSupabase = createClient(url, serviceKey, {
      global: {
        fetch: (input, init) =>
          fetch(input, {
            ...init,
            signal: init?.signal ?? AbortSignal.timeout(RPC_TIMEOUT_MS),
          }),
      },
    });
    cachedSupabaseKey = key;
  }
  return cachedSupabase;
}

function constantTimeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) {
    diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  }
  return diff === 0;
}

serve(async (req: Request) => {
  // Xử lý Preflight CORS Request
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  if (req.method !== "POST") {
    return new Response(
      JSON.stringify({ success: false, error: "Chỉ hỗ trợ phương thức POST cho Webhook SePay" }),
      { status: 405, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  }

  try {
    // 1. Trích xuất SePay API Key từ Header hoặc Query Param theo chuẩn SePay
    // SePay gửi header: `Authorization: Apikey <api_key>`
    const authHeader = req.headers.get("Authorization") || req.headers.get("authorization") || "";
    let apiKey = "";

    if (authHeader.startsWith("Apikey ")) {
      apiKey = authHeader.substring(7).trim();
    } else if (authHeader.startsWith("Bearer ")) {
      apiKey = authHeader.substring(7).trim();
    } else if (authHeader.length > 0) {
      apiKey = authHeader.trim();
    }

    if (!apiKey) {
      apiKey = req.headers.get("x-sepay-key") || req.headers.get("x-api-key") || "";
    }

    // Chặn đứng ngay tại vành đai Edge nếu thiếu API Key trong Header (không nhận qua query string)
    if (!apiKey) {
      console.warn("[SePay Webhook Security]: Bị từ chối do thiếu API Key xác thực.");
      return new Response(
        JSON.stringify({
          success: false,
          error: "401 Unauthorized: Thiếu API Key xác thực Webhook SePay. Vui lòng cấu hình Authorization header.",
        }),
        { status: 401, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    // Kiểm tra tùy chọn Master Key riêng trên header x-master-webhook-key để không xung đột key từng tòa nhà
    const masterEnvKey = Deno.env.get("SEPAY_WEBHOOK_MASTER_KEY");
    const masterHeaderKey = req.headers.get("x-master-webhook-key") || "";
    if (masterEnvKey && masterHeaderKey && !constantTimeEqual(masterHeaderKey, masterEnvKey)) {
      console.warn("[SePay Webhook Security]: x-master-webhook-key không khớp.");
      return new Response(
        JSON.stringify({
          success: false,
          error: "401 Unauthorized: Master Key xác thực Webhook không hợp lệ.",
        }),
        { status: 401, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    // 2. Parse JSON Payload từ SePay
    let payload: Record<string, any>;
    try {
      const parsed = await req.json();
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
        return new Response(
          JSON.stringify({ success: false, error: "400 Bad Request: Payload JSON phải là một object hợp lệ." }),
          { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }
      payload = parsed;
    } catch (_e) {
      return new Response(
        JSON.stringify({ success: false, error: "400 Bad Request: Dữ liệu JSON không hợp lệ." }),
        { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    // 3. Khởi tạo Supabase Client với Service Role Key để gọi RPC nội bộ
    const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
    const supabaseServiceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";

    if (!supabaseUrl || !supabaseServiceKey) {
      console.error("[SePay Webhook Error]: Thiếu cấu hình SUPABASE_URL hoặc SUPABASE_SERVICE_ROLE_KEY.");
      return new Response(
        JSON.stringify({ success: false, error: "Lỗi cấu hình máy chủ cơ sở dữ liệu" }),
        { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    const supabase = getServiceSupabaseClient(supabaseUrl, supabaseServiceKey);

    // 4. Gọi RPC `process_sepay_webhook` với p_api_key bắt buộc để thẩm định đối chiếu trong DB
    const { data, error } = await supabase.rpc("process_sepay_webhook", {
      p_payload: payload,
      p_api_key: apiKey,
    });

    if (error) {
      console.error("[SePay Webhook RPC Error]:", error);
      const errMsg = error.message || "";
      const errCode = (error as { code?: string }).code || "";
      const isAuthError = errMsg.includes("401") || errMsg.includes("API Key");
      const isTransientError =
        errMsg.includes("Timeout") ||
        errMsg.includes("AbortError") ||
        errMsg.includes("FetchError") ||
        errCode === "57014" ||
        errCode === "40P01" ||
        errCode === "55P03" ||
        errCode.startsWith("08");

      if (isAuthError) {
        return new Response(
          JSON.stringify({ success: false, error: "401 Unauthorized: Xác thực Webhook thất bại." }),
          { status: 401, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }
      if (isTransientError) {
        return new Response(
          JSON.stringify({ success: false, error: "Hệ thống đang bận hoặc quá thời gian xử lý, vui lòng thử lại." }),
          { status: 503, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }
      return new Response(
        JSON.stringify({ success: false, error: "Dữ liệu webhook không hợp lệ hoặc không thể xử lý." }),
        { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    // 5. Trả về HTTP 200 OK để SePay xác nhận Webhook thành công (tránh retry lặp)
    return new Response(
      JSON.stringify({
        success: true,
        message: "Đã xử lý biến động số dư SePay thành công",
        data: data,
      }),
      { status: 200, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  } catch (err: any) {
    console.error("[SePay Webhook Exception]:", err);
    return new Response(
      JSON.stringify({ success: false, error: "Lỗi máy chủ nội bộ khi xử lý webhook SePay" }),
      { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  }
});
