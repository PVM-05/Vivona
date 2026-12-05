// Supabase Edge Function: create-vnpay-url
// Nhiệm vụ: Khởi tạo URL thanh toán VNPay 2.1.0 phía server bảo mật (Server-Authoritative).
// Kiểm soát toàn vẹn tài chính từ DB, thẩm định quyền RBAC (kèm ủy quyền get_effective_user_role),
// tính trừ số tiền đã trả từng phần, đọc secret an toàn từ building_payment_secrets.

import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient, SupabaseClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": Deno.env.get("ALLOWED_ORIGIN") || "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

const VNPAY_CONFIG_TTL_MS = 60 * 1000;
const RPC_TIMEOUT_MS = 10000;
const MAX_CACHE_ENTRIES = 200;
let cachedSupabase: SupabaseClient | null = null;
let cachedSupabaseKey = "";
const hmacKeyCache = new Map<string, CryptoKey>();
const vnpayConfigCache = new Map<
  string,
  { tmnCode: string; vnpayActive: boolean; hashSecret: string; expiresAt: number }
>();

function encodeVnpayParam(val: string): string {
  return encodeURIComponent(val).replace(/%20/g, "+");
}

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

/**
 * Tính toán chữ ký HMAC-SHA512 theo chuẩn VNPay (tái sử dụng CryptoKey)
 */
async function computeHmacSha512(secret: string, data: string): Promise<string> {
  const enc = new TextEncoder();
  let key = hmacKeyCache.get(secret);
  if (!key) {
    key = await crypto.subtle.importKey(
      "raw",
      enc.encode(secret),
      { name: "HMAC", hash: "SHA-512" },
      false,
      ["sign"]
    );
    if (hmacKeyCache.size >= 64) {
      hmacKeyCache.clear();
    }
    hmacKeyCache.set(secret, key);
  }
  const signature = await crypto.subtle.sign("HMAC", key, enc.encode(data));
  return Array.from(new Uint8Array(signature))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

async function getCachedVnpayBuildingConfig(
  supabase: SupabaseClient,
  buildingId: string
): Promise<{ tmnCode: string; vnpayActive: boolean; hashSecret: string } | null> {
  const cached = vnpayConfigCache.get(buildingId);
  if (cached && Date.now() < cached.expiresAt) {
    return cached;
  }

  const [configRes, secretRes] = await Promise.all([
    supabase
      .from("building_payment_configs")
      .select("vnpay_tmn_code, vnpay_is_active")
      .eq("building_id", buildingId)
      .eq("is_active", true)
      .maybeSingle(),
    supabase
      .from("building_payment_secrets")
      .select("vnpay_hash_secret")
      .eq("building_id", buildingId)
      .maybeSingle(),
  ]);

  const paymentConfig = configRes.data;
  if (!paymentConfig || !paymentConfig.vnpay_is_active || !paymentConfig.vnpay_tmn_code) {
    return null;
  }

  const hashSecret = secretRes.data?.vnpay_hash_secret || "";
  if (!hashSecret) {
    return {
      tmnCode: paymentConfig.vnpay_tmn_code,
      vnpayActive: true,
      hashSecret: "",
    };
  }

  const entry = {
    tmnCode: paymentConfig.vnpay_tmn_code as string,
    vnpayActive: true,
    hashSecret,
    expiresAt: Date.now() + VNPAY_CONFIG_TTL_MS,
  };
  if (vnpayConfigCache.size >= MAX_CACHE_ENTRIES && !vnpayConfigCache.has(buildingId)) {
    const firstKey = vnpayConfigCache.keys().next().value;
    if (firstKey) vnpayConfigCache.delete(firstKey);
  }
  vnpayConfigCache.set(buildingId, entry);
  return entry;
}

/**
 * Định dạng Date thành yyyyMMddHHmmss theo múi giờ Việt Nam (UTC+7)
 */
function formatVnpayDate(date: Date): string {
  // Chuyển sang giờ UTC+7
  const utc = date.getTime() + date.getTimezoneOffset() * 60000;
  const vnTime = new Date(utc + 7 * 3600000);

  const pad = (n: number) => n.toString().padStart(2, "0");
  const y = vnTime.getFullYear().toString();
  const m = pad(vnTime.getMonth() + 1);
  const d = pad(vnTime.getDate());
  const h = pad(vnTime.getHours());
  const min = pad(vnTime.getMinutes());
  const s = pad(vnTime.getSeconds());
  return `${y}${m}${d}${h}${min}${s}`;
}

serve(async (req: Request) => {
  // Xử lý Preflight CORS Request
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  if (req.method !== "POST") {
    return new Response(JSON.stringify({ error: "Method not allowed" }), {
      status: 405,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }

  try {
    const authHeader = req.headers.get("Authorization");
    if (!authHeader || !authHeader.startsWith("Bearer ")) {
      return new Response(JSON.stringify({ error: "Yêu cầu đăng nhập để khởi tạo thanh toán" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const token = authHeader.replace("Bearer ", "").trim();

    const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
    const supabaseServiceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
    if (!supabaseUrl || !supabaseServiceKey) {
      return new Response(JSON.stringify({ error: "Lỗi cấu hình Supabase phía máy chủ" }), {
        status: 500,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const supabase = getServiceSupabaseClient(supabaseUrl, supabaseServiceKey);

    // 1 & 2. Song song xác thực JWT và parse body JSON
    const [authRes, body] = await Promise.all([
      supabase.auth.getUser(token),
      req.json().catch(() => ({})),
    ]);
    const { data: userData, error: authError } = authRes;
    if (authError || !userData?.user) {
      return new Response(JSON.stringify({ error: "Phiên đăng nhập không hợp lệ hoặc đã hết hạn" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }
    const userId = userData.user.id;
    const invoiceId = body.invoice_id as string | undefined;
    const bankCode = body.bank_code as string | undefined;

    if (!invoiceId) {
      return new Response(JSON.stringify({ error: "Thiếu mã định danh hóa đơn (invoice_id)" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // 3. Kiểm tra trạng thái tài khoản + truy vấn Hóa đơn & Tòa nhà trước khi kiểm tra RBAC
    const [userRes, invoiceRes] = await Promise.all([
      supabase
        .from("users")
        .select("is_active, is_locked")
        .eq("id", userId)
        .maybeSingle(),
      supabase
        .from("invoices")
        .select("id, total_amount, payment_code, status, apartment_id, apartments(building_id)")
        .eq("id", invoiceId)
        .maybeSingle(),
    ]);

    if (userRes.error || !userRes.data || userRes.data.is_active !== true || userRes.data.is_locked === true) {
      return new Response(JSON.stringify({ error: "Tài khoản của bạn đã bị khóa hoặc chưa được kích hoạt" }), {
        status: 403,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const invoice = invoiceRes.data;
    if (invoiceRes.error || !invoice) {
      return new Response(JSON.stringify({ error: "Không tìm thấy hóa đơn tương ứng" }), {
        status: 404,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const aptRel = (invoice as { apartments?: { building_id?: string } | Array<{ building_id?: string }> }).apartments;
    const buildingId = Array.isArray(aptRel) ? aptRel[0]?.building_id : aptRel?.building_id;
    if (!buildingId) {
      return new Response(JSON.stringify({ error: "Căn hộ không gắn với tòa nhà hợp lệ" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // 4. Kiểm tra RBAC / sở hữu căn hộ TRƯỚC khi truy vấn số liệu thanh toán & bí mật tòa nhà
    const rbacRes = await supabase.rpc("has_building_role", {
      p_building_id: buildingId,
      p_required_roles: ["admin", "management", "manager", "owner", "accountant"],
      p_user_id: userId,
    });

    if (rbacRes.error) {
      console.error("[create-vnpay-url RBAC error]:", rbacRes.error);
      return new Response(JSON.stringify({ error: "Lỗi xác thực quyền thanh toán" }), {
        status: 500,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const isStaffOrManagement = rbacRes.data === true;

    if (!isStaffOrManagement) {
      const { data: linkRecord, error: linkErr } = await supabase
        .from("residents_apartments")
        .select("id")
        .eq("user_id", userId)
        .eq("apartment_id", invoice.apartment_id)
        .eq("status", "active")
        .limit(1)
        .maybeSingle();

      if (linkErr) {
        console.error("[create-vnpay-url resident link error]:", linkErr);
        return new Response(JSON.stringify({ error: "Lỗi kiểm tra quyền căn hộ" }), {
          status: 500,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      if (!linkRecord) {
        return new Response(JSON.stringify({ error: "Bạn không có quyền thực hiện thanh toán cho căn hộ này" }), {
          status: 403,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }
    }

    // 5. Kiểm tra trạng thái hóa đơn hợp lệ để thanh toán
    if (invoice.status === "paid") {
      return new Response(JSON.stringify({ error: "Hóa đơn này đã được thanh toán toàn bộ" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    if (!["unpaid", "pending", "overdue"].includes(String(invoice.status))) {
      return new Response(JSON.stringify({ error: "Trạng thái hóa đơn hiện tại không cho phép thanh toán trực tuyến" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    if (!invoice.payment_code || invoice.payment_code.trim().length === 0) {
      return new Response(JSON.stringify({ error: "Hóa đơn chưa có mã thanh toán hợp lệ (payment_code)" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // 6. Song song tính số tiền còn lại & nạp cấu hình VNPay của tòa nhà (chỉ sau khi RBAC pass)
    const [paidTxnsRes, vnpayConfig] = await Promise.all([
      supabase
        .from("payment_transactions")
        .select("amount")
        .eq("invoice_id", invoiceId)
        .in("status", ["SUCCESS", "PARTIAL_PAID"]),
      getCachedVnpayBuildingConfig(supabase, buildingId),
    ]);

    if (paidTxnsRes.error) {
      console.error("[create-vnpay-url paidTxns error]:", paidTxnsRes.error);
      return new Response(JSON.stringify({ error: "Không thể xác minh số dư đã thanh toán của hóa đơn" }), {
        status: 500,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const paidAmount = (paidTxnsRes.data || []).reduce(
      (sum: number, tx: { amount?: number | string }) => sum + (Number(tx.amount) || 0),
      0
    );
    const totalAmount = Number(invoice.total_amount) || 0;
    const remainingAmount = Math.max(0, totalAmount - paidAmount);

    if (remainingAmount <= 0) {
      return new Response(JSON.stringify({ error: "Hóa đơn này đã được thanh toán toàn bộ" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    if (!vnpayConfig || !vnpayConfig.vnpayActive || !vnpayConfig.tmnCode) {
      return new Response(JSON.stringify({ error: "Tòa nhà hiện chưa kích hoạt cổng thanh toán trực tuyến VNPay" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const hashSecret = vnpayConfig.hashSecret;
    if (!hashSecret) {
      return new Response(JSON.stringify({ error: "Chưa cấu hình khóa bí mật VNPay cho tòa nhà" }), {
        status: 500,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const paymentConfig = { vnpay_tmn_code: vnpayConfig.tmnCode };

    // 8. Tạo các tham số VNPay 2.1.0
    const rawIp = req.headers.get("x-forwarded-for") || req.headers.get("cf-connecting-ip") || "127.0.0.1";
    const ipAddr = rawIp.split(",")[0].trim();

    const returnUrl = Deno.env.get("VNPAY_RETURN_URL") || "https://vivona.web.app/payment-result";
    const vnpAmount = Math.round(remainingAmount * 100).toString();
    const createDate = formatVnpayDate(new Date());
    // Mỗi lần khởi tạo phiên thanh toán VNPay phải có vnp_TxnRef duy nhất (<payment_code>_<HHmmss>)
    const attemptSuffix = createDate.slice(-6) + Math.floor(Math.random() * 90 + 10).toString();
    const txnRef = `${invoice.payment_code}_${attemptSuffix}`;

    const params: Record<string, string> = {
      vnp_Version: "2.1.0",
      vnp_Command: "pay",
      vnp_TmnCode: paymentConfig.vnpay_tmn_code,
      vnp_Amount: vnpAmount,
      vnp_CurrCode: "VND",
      vnp_TxnRef: txnRef,
      vnp_OrderInfo: `Thanh toan hoa don ${txnRef}`,
      vnp_OrderType: "billpayment",
      vnp_Locale: "vn",
      vnp_ReturnUrl: returnUrl,
      vnp_IpAddr: ipAddr,
      vnp_CreateDate: createDate,
    };

    if (bankCode && bankCode.trim().length > 0) {
      params["vnp_BankCode"] = bankCode.trim();
    }

    // Sắp xếp tham số theo alphabet
    const sortedKeys = Object.keys(params).sort();
    const signPairs: string[] = [];
    const queryPairs: string[] = [];

    for (const key of sortedKeys) {
      const val = params[key];
      if (val !== undefined && val !== null && val.length > 0) {
        signPairs.push(`${encodeVnpayParam(key)}=${encodeVnpayParam(val)}`);
        queryPairs.push(`${encodeVnpayParam(key)}=${encodeVnpayParam(val)}`);
      }
    }

    const signData = signPairs.join("&");
    const secureHash = await computeHmacSha512(hashSecret, signData);
    queryPairs.push(`vnp_SecureHash=${secureHash}`);

    const isSandbox = Deno.env.get("VNPAY_IS_SANDBOX") !== "false";
    const baseEndpoint = isSandbox
      ? "https://sandbox.vnpayment.vn/paymentv2/vpcpay.html"
      : "https://pay.vnpayment.vn/vpcpay.html";

    const paymentUrl = `${baseEndpoint}?${queryPairs.join("&")}`;

    return new Response(
      JSON.stringify({
        success: true,
        payment_url: paymentUrl,
        txn_ref: txnRef,
        amount: remainingAmount,
      }),
      {
        status: 200,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      }
    );
  } catch (err: any) {
    console.error("[create-vnpay-url error]:", err);
    return new Response(
      JSON.stringify({ error: "Lỗi xử lý nội bộ máy chủ khi tạo liên kết VNPay" }),
      {
        status: 500,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      }
    );
  }
});
