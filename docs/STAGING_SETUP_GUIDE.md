# Hướng Dẫn Dựng Môi Trường Staging & Kiểm Chứng Trước Production — Vivona

> **Mục tiêu:** Mọi thay đổi DDL/RLS/RPC (`supabase/migrations/`) và Edge Functions (`supabase/functions/`) **bắt buộc** phải chạy và vượt qua bài test runtime trên **Staging** (hoặc Local Supabase Docker) trước khi đẩy lên Production (`vpgimjyyechhuofjghsb`).

---

## 1. Kiến Trúc Tách Bạch Môi Trường

| Môi trường | Project / Endpoint | Mục đích | Dữ liệu |
| :--- | :--- | :--- | :--- |
| **Local / CI** | `127.0.0.1:54322` (`supabase start`) | Phát triển, replay 55 migrations từ DB trắng | `supabase/seed.sql` |
| **Staging** | Supabase Project riêng (`vivona-staging`) | Chạy `db push`, test SQL/RLS runtime, SePay/VNPay Sandbox, FCM test | Dữ liệu giả lập / ẩn danh |
| **Production** | `vpgimjyyechhuofjghsb` | Phục vụ cư dân & BQL thực tế | Dữ liệu thật (PDPL 2026) |

---

## 2. Quy Trình 5 Bước Đẩy Migration & Edge Functions Qua Staging

### Bước 1: Liên kết & đẩy toàn bộ Migration lên Staging
```powershell
npx --yes supabase link --project-ref <STAGING_PROJECT_REF>
npx --yes supabase db push --remote --yes
npx --yes supabase migration list --remote
```
Xác nhận `local` và `remote` khớp 100% (hiện tại **55/55** migrations).

### Bước 2: Chạy Bộ Kiểm Thử Runtime PostgreSQL (`BEGIN; ... ROLLBACK;`)
Mở **SQL Editor** trên Staging (hoặc chạy qua `psql`) với tệp [rls_and_rpc_runtime_smoke.sql](../supabase/tests/rls_and_rpc_runtime_smoke.sql):
- Kiểm tra tự động `0` bảng thiếu RLS, `0` policy `USING (true)` mở rộng trái phép, `0` hàm `SECURITY DEFINER` thiếu `search_path`, `0` overload hàm, `0` tham chiếu sai cột `role_delegations`.
- Kiểm tra thực thi thật các hàm lõi dưới vai trò `authenticated` (`aal2`) và `anon` bên trong transaction tự động `ROLLBACK` (không làm bẩn dữ liệu Staging).

### Bước 3: Triển khai & Smoke Test 4 Edge Functions trên Staging
```powershell
npx --yes supabase functions deploy create-vnpay-url --no-verify-jwt --yes
npx --yes supabase functions deploy vnpay-ipn --no-verify-jwt --yes
npx --yes supabase functions deploy sepay-webhook --no-verify-jwt --yes
npx --yes supabase functions deploy send-fcm-notification --no-verify-jwt --yes
```
Kiểm tra:
- `create-vnpay-url` trả `401` khi thiếu JWT, tạo URL hợp lệ với JWT thật.
- `sepay-webhook` trả `401` nếu thiếu header `Authorization` / `x-api-key` (không nhận `?api_key=` qua URL).
- `send-fcm-notification` trả `401` khi thiếu `Bearer <service_role>` hoặc `x-webhook-secret`.

### Bước 4: Chạy Gate Kiểm Định Tự Động Phía Flutter
```powershell
dart analyze --fatal-infos
flutter test --no-pub test/contracts/ test/security/ test/e2e/
```

### Bước 5: Thăng Cấp Lên Production (`vpgimjyyechhuofjghsb`)
Chỉ sau khi Bước 1–4 đạt **100% PASS** trên Staging mới chuyển link sang `vpgimjyyechhuofjghsb`:
1. Sao lưu bản dump Production qua Supabase Dashboard hoặc `pg_dump` trước khi đẩy thay đổi schema.
2. Liên kết và đẩy migration đã kiểm định: `npx --yes supabase link --project-ref vpgimjyyechhuofjghsb` rồi `npx --yes supabase db push --remote --yes`.
3. Triển khai các Edge Functions liên quan và rà soát lại bằng truy vấn chỉ đọc trong [supabase/tests/rls_and_rpc_runtime_smoke.sql](../supabase/tests/rls_and_rpc_runtime_smoke.sql).
