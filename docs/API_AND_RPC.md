# Danh Mục Stored Procedures & API Contracts (Vivona)

> Toàn bộ các thao tác tài chính, đặt lịch tiện ích, phát hành hóa đơn hàng loạt và hủy lịch trong Vivona đều được đóng gói thành các **PostgreSQL Remote Procedure Calls (RPC)** thực thi nguyên tử (ACID Transactions). Nếu có bất kỳ lỗi nào xảy ra trong chuỗi xử lý, PostgreSQL sẽ tự động Rollback toàn bộ trạng thái, ngăn ngừa tuyệt đối rác dữ liệu.

---

## 1. Danh Sách RPCs Cốt Lõi Hệ Thống (53 Migrations Production)

> **Lưu ý An Ninh:** Hàm thử nghiệm cũ `simulate_unified_payment` đã bị **thu hồi quyền thực thi trên Production** (chỉ giữ quyền quản trị/service). Mọi luồng thanh toán thương mại bắt buộc đi qua `sepay-webhook` (`process_sepay_webhook`), `vnpay-ipn` hoặc `record_manual_payment` / `record_manual_amenity_payment` (BQL/Kế toán xác nhận).

| STT | Tên Stored Procedure | Quyền Hạn (RBAC & Tenant-Scoped) | Mục Đích Nghiệp Vụ |
| :--- | :--- | :--- | :--- |
| 1 | `create_invoice_with_items` | `is_building_staff` (`accountant`, `admin`, `management`, `manager`, `owner`) | Tạo hóa đơn kèm mảng hạng mục phí nguyên tử, tính tổng tiền trước khi kích hoạt thông báo. |
| 2 | `generate_valid_bulk_invoices` | `is_building_staff` (`accountant`, `admin`, `management`, `manager`, `owner`) | Lập hóa đơn hàng loạt theo danh sách căn hộ thuộc tòa nhà đang chọn, tránh phát hành trùng kỳ. |
| 3 | `process_sepay_webhook` | `service_role` (Edge Function `sepay-webhook`) | Gạch nợ biến động số dư VietQR SePay theo `building_id`, hỗ trợ trả góp/nộp thừa (`apartment_ledger_entries`). |
| 4 | `reconcile_unmatched_payment_transaction` | `is_building_staff` (`accountant`, `admin`, `management`, `manager`, `owner`) | Đối soát giao dịch chưa khớp (`UNMATCHED`) vào hóa đơn thực tế trên Bàn Kế toán Web. |
| 5 | `record_manual_payment` | `is_building_staff` (`accountant`, `admin`, `management`, `manager`, `owner`) | BQL/Kế toán xác nhận thu tiền trực tiếp tại quầy và chuyển hóa đơn sang `paid`. |
| 6 | `book_amenity_slot` | `can_access_apartment` (`resident`, `management`) | Đặt lịch tiện ích kiểm tra khớp tòa nhà, sức chứa thực tế, bảo trì và đẩy vào danh sách chờ (`waitlist`). |
| 7 | `cancel_amenity_booking` | Chính chủ hoặc `is_building_staff` | Tự hủy lịch an toàn và kích hoạt trigger đôn người trong danh sách chờ (`waitlist`) lên thay thế. |
| 8 | `check_and_generate_invoice_due_reminders` | `service_role`, `cron_job`, `is_building_staff` | Quét tự động hóa đơn chưa thanh toán theo 3 cấp độ (trước hạn 3 ngày, đúng hạn, quá hạn). |
| 9 | `approve_meter_reading` | `is_building_staff` (`accountant`, `admin`, `management`, `technician`, `staff`) | Thẩm định chỉ số điện nước, chống lùi số và kết chuyển hóa đơn dịch vụ. |
| 10 | `record_maintenance_fund_transaction` | `is_building_staff` (`admin`, `management`, `manager`, `owner`, `accountant`) | Thu/chi Quỹ Bảo Trì 2% tòa nhà với chữ ký thống nhất, tự động ghi sổ cái kiểm toán. |
| 11 | `record_pdpl_consent` | `authenticated` (Chính chủ `auth.uid()`) | Ghi nhận/rút lại bằng chứng đồng thuận xử lý dữ liệu cá nhân theo Luật 91/2025/QH15. |
| 12 | `get_effective_user_role` | `authenticated` / helper nội bộ | Tính toán vai trò thực tế kết hợp ủy quyền có thời hạn (`role_delegations`) theo tòa nhà. |
| 13 | `get_building_dashboard_kpis` | `authenticated` / `service_role` (`is_super_admin` hoặc `get_user_accessible_staff_buildings`) | Tổng hợp toàn bộ KPI căn hộ, cư dân, phản ánh, liên kết, phương tiện, chỉ số, tài chính kỳ hiện tại & xu hướng 6 tháng phía PostgreSQL. |

---

## 2. Chi Tiết Hợp Đồng Giao Tiếp (Contract Specification)

### 2.1. RPC: `create_invoice_with_items`
Tạo một hóa đơn mới kèm danh sách các hạng mục phí con trong một giao dịch ACID.

- **Chữ ký (Signature):**
  ```sql
  create_invoice_with_items(
      p_apartment_id UUID,
      p_period CHARACTER VARYING,
      p_due_date DATE,
      p_items JSONB
  ) RETURNS UUID
  ```
- **Tham số vào:**
  - `p_apartment_id`: ID căn hộ cần lập hóa đơn.
  - `p_period`: Kỳ thu phí (VD: `'2026-11'` hoặc `'11/2026'`).
  - `p_due_date`: Hạn chót thanh toán (VD: `'2026-11-30'`).
  - `p_items`: Mảng JSON chứa chi tiết các khoản phí:
    ```json
    [
      {"fee_type": "management", "unit_price": 10000, "quantity": 75},
      {"fee_type": "electricity", "unit_price": 3500, "quantity": 120},
      {"fee_type": "water", "unit_price": 18000, "quantity": 8}
    ]
    ```
- **Giá trị trả về:** `UUID` của hóa đơn vừa tạo trong bảng `invoices`.
- **Cơ chế lỗi:** Nếu bất kỳ item nào sai cấu trúc hoặc không thể ghi vào DB, toàn bộ thao tác bị hủy và trả về mã lỗi `400 / 500`.

---

### 2.2. RPC: `generate_valid_bulk_invoices`
Phát hành hóa đơn hàng loạt cho toàn bộ cơ sở hoặc danh sách căn hộ được chọn lọc trước.

- **Chữ ký (Signature):**
  ```sql
  generate_valid_bulk_invoices(
      p_period DATE,
      p_due_date DATE,
      p_notes TEXT DEFAULT NULL,
      p_target_apartment_ids UUID[] DEFAULT NULL
  ) RETURNS TABLE(created_count INT, skipped_count INT)
  ```
- **Nghiệp vụ:**
  - Quét danh sách căn hộ thuộc mục tiêu (`p_target_apartment_ids` hoặc toàn bộ căn hộ đang có người ở).
  - Kiểm tra điều kiện: Căn hộ nào đã có hóa đơn trong kỳ `p_period` sẽ tự động bỏ qua (`skipped_count`).
  - Tự động trích xuất biểu phí mặc định từ `building_fee_configs` để tính toán tiền phòng, phí quản lý, phí gửi xe.
- **Giá trị trả về:** Bảng kết quả gồm số lượng hóa đơn tạo thành công (`created_count`) và số lượng bị bỏ qua (`skipped_count`).

---

### 2.3. RPC: `process_sepay_webhook` (Thay thế luồng thanh toán giả lập)
Hàm `simulate_unified_payment` đã bị thu hồi quyền trên Production; giao dịch VietQR thực tế đi qua Edge Function `sepay-webhook` gọi `process_sepay_webhook(p_payload JSONB, p_api_key TEXT)` (và luồng thẻ/ví đi qua `create-vnpay-url` -> `vnpay-ipn`):
- Đối chiếu bắt buộc `p_api_key` với bảng bí mật `building_payment_secrets` theo **đúng `building_id` của hóa đơn** (chống Cross-Tenant Spoofing).
- Sử dụng `Idempotency Key` (`gateway_transaction_id`) + khóa dòng `FOR UPDATE`, hỗ trợ cộng dồn thanh toán từng phần (`PARTIAL_PAID`) và ghi Có tiền nộp thừa (`OVERPAID`) vào sổ cái căn hộ `apartment_ledger_entries`.
- Khi thanh toán thủ công tại quầy, BQL/Kế toán sử dụng `record_manual_payment` (hóa đơn) hoặc `record_manual_amenity_payment` (tiện ích).

---

### 2.4. RPC: `cancel_amenity_booking`
Cư dân hoặc Ban quản lý tự hủy lịch sử dụng tiện ích nội khu an toàn.

- **Chữ ký (Signature):**
  ```sql
  cancel_amenity_booking(p_booking_id UUID) RETURNS JSONB
  ```
- **Nghiệp vụ tự động hóa:**
  1. Kiểm tra quyền: Người gọi phải là người đặt lịch (`booked_by = auth.uid()`) hoặc nhân sự quản lý (`management`).
  2. Cập nhật trạng thái phiếu hiện tại sang `'cancelled'`.
  3. Quét bảng `amenity_bookings` tìm kiếm người đang ở hàng chờ (`status = 'waitlist'`) sớm nhất cùng khung giờ.
  4. Nếu có người chờ: Tự động đôn lên trạng thái `'confirmed'` hoặc `'pending_payment'`, tự động gửi thông báo chúc mừng tới điện thoại của họ.
  5. Trả về kết quả:
     ```json
     {"success": true, "promoted_booking_id": "uuid-cua-nguoi-ke-tiep"}
     ```

---

### 2.5. RPC: `check_and_generate_invoice_due_reminders`
Quét và tự động phát hành thông báo nhắc phí đa tầng.

- **Chữ ký (Signature):**
  ```sql
  check_and_generate_invoice_due_reminders(p_building_id UUID DEFAULT NULL) RETURNS INT
  ```
- **Quy tắc 3 Cấp Độ Cảnh Báo:**
  1. **Trước hạn 3 ngày (`invoice_due_soon`):** Hóa đơn có `due_date - CURRENT_DATE = 3`.
  2. **Đúng hạn hôm nay (`invoice_due_today`):** Hóa đơn có `due_date = CURRENT_DATE`.
  3. **Đã quá hạn (`invoice_overdue`):** Hóa đơn có `due_date < CURRENT_DATE` và chưa đóng tiền (`unpaid`).
- **Chống làm phiền (Rate Limiting):** Mỗi hóa đơn chỉ nhận tối đa 1 thông báo cùng loại trong vòng 24 giờ.
- **Giá trị trả về:** Tổng số thông báo đã được gửi đi thành công (`INT`).

---

### 2.6. RPC: `process_bank_payment_webhook`
Nhận Webhook biến động số dư từ cổng ngân hàng / VietQR Napas 247 để tự động gạch nợ hóa đơn chuẩn thương mại.

- **Chữ ký (Signature):**
  ```sql
  process_bank_payment_webhook(p_payload JSONB) RETURNS JSONB
  ```
- **Tham số vào:**
  - `p_payload`: Dữ liệu biến động số dư từ ngân hàng (chứa `gateway_transaction_id`, `amount`, `content` / `description`).
- **Nghiệp vụ cốt lõi:**
  1. **Idempotency Key:** Kiểm tra `gateway_transaction_id` trong `payment_transactions`, từ chối trùng lặp (`DUPLICATE`).
  2. **Khóa bản ghi (Row Locking):** Khóa hóa đơn tương ứng với `FOR UPDATE` theo `payment_code` trích xuất từ nội dung chuyển khoản.
  3. **Tự động gạch nợ:** Nếu số tiền nhận $\ge$ `total_amount`, cập nhật `invoices.status = 'paid'`, sinh mã biên nhận `receipt_number`.
  4. **Kích hoạt Audit & Notification:** Kích hoạt trigger `trg_audit_invoice_changes` (ghi nhật ký kiểm toán bất biến) và `trg_notify_on_invoice_paid` (bắn thông báo biên lai tới cư dân).
  5. **Xử lý bất thường:** Tự động phát hiện và phân loại `UNMATCHED` (không tìm thấy hóa đơn), `OVERPAID` (nộp thừa tiền), `PARTIAL_PAID` (nộp thiếu tiền).

---

### 2.7. RPC: `get_effective_user_role`
Tính toán vai trò thực tế của người dùng kết hợp ủy quyền vai trò có thời hạn (`role_delegations`).

- **Chữ ký (Signature):**
  ```sql
  get_effective_user_role(p_user_id UUID, p_building_id UUID DEFAULT NULL) RETURNS TEXT
  ```
- **Nghiệp vụ:**
  - Kiểm tra các ủy quyền còn hiệu lực trong bảng `role_delegations` (`now() BETWEEN start_date AND end_date` và `is_revoked = false`).
  - Trả về vai trò được ủy quyền ưu tiên cao hơn (VD: `resident` được ủy quyền quyền `management` trong 7 ngày) hoặc trả về vai trò gốc từ bảng `users`.

---

### 2.8. RPC: `get_building_dashboard_kpis`
Tổng hợp toàn bộ chỉ số Dashboard Ban Quản Lý trực tiếp trên PostgreSQL để loại bỏ full-table scan trên client.

- **Chữ ký (Signature):**
  ```sql
  get_building_dashboard_kpis(p_building_id UUID DEFAULT NULL) RETURNS JSONB
  ```
- **Quyền thực thi:** `authenticated`, `service_role` (đã `REVOKE ALL FROM PUBLIC, anon`; kiểm tra RBAC qua `is_super_admin()` và `get_user_accessible_staff_buildings()`).
- **Dữ liệu trả về:** `total_apartments`, `empty_apartments`, `occupied_apartments`, `total_residents`, `pending_issues_count`, `in_progress_issues_count`, `pending_link_requests_count`, `pending_confirmation_invoices_count`, `pending_meter_readings_count`, `pending_anomaly_readings_count`, `pending_vehicles_count`, `financial_stats` (kỳ hiện tại theo múi giờ Việt Nam), và `revenue_trend` (6 tháng gần nhất).

