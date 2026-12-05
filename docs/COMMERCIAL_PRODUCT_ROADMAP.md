# Lộ Trình Phát Triển Sản Phẩm Thương Mại Vivona (Commercial Roadmap)

> **Mô hình kinh doanh:** B2B SaaS đa tenant dành cho (a) Các công ty quản lý vận hành chung cư, (b) Ban quản trị tòa nhà tự quản, (c) Chuỗi nhà trọ / căn hộ dịch vụ cho thuê chuyên nghiệp. Cư dân và khách thuê sử dụng ứng dụng di động miễn phí.

---

## PHẦN 1: Nguyên Tắc Định Hướng Sản Phẩm

### 3 Trụ Cột Giá Trị Cốt Lõi (Value Propositions để bán được):
1. **Thu phí đúng, đủ, nhanh:** Giảm tỷ lệ nợ đọng là lợi tức đầu tư (ROI) dễ chứng minh nhất đối với Ban Quản Lý và Chủ tòa nhà.
2. **Minh bạch:** Cư dân và khách thuê thấy rõ tiền của mình đi đâu (biên lai điện tử, quỹ bảo trì), sự cố kỹ thuật được xử lý tới đâu (timeline minh bạch).
3. **Giảm việc thủ công cho BQL:** Hóa đơn tự động, nhắc nợ thông minh đa tầng, sổ sách và đối soát ngân hàng tự động.

### Phạm Vi Pháp Lý Việt Nam Bắt Buộc Tuân Thủ (Cập Nhật Thực Tế 2026):
- **Luật Bảo vệ dữ liệu cá nhân 91/2025/QH15 & Nghị định 356/2025/NĐ-CP (Hiệu lực 01/01/2026):** Bảo mật tuyệt đối dữ liệu định danh cư dân (CCCD, SĐT, tài khoản ngân hàng, biển số xe, ảnh giấy tờ), bắt buộc phân quyền theo vai trò (RBAC) và cách ly đa tenant (Tenant Isolation).
- **Luật Nhà ở 27/2023/QH15 & Văn bản hướng dẫn thi hành:** Quản lý Quỹ bảo trì 2% tách biệt tài khoản ngân hàng, công bố thu chi minh bạch công khai, số hóa hội nghị nhà chung cư và biểu quyết điện tử có giá trị pháp lý theo diện tích sở hữu m2.
- **Nghị định 254/2026/NĐ-CP (Hiệu lực 01/07/2026):** Quy chuẩn hóa đơn điện tử, biên lai thu tiền điện tử và chứng từ thu chi minh bạch có mã tra cứu lookup code và mã QR đối soát.
- **Quy chuẩn An Toàn PCCC Hiện Hành:** Quản lý an toàn phòng cháy chữa cháy số, cam kết phản ứng sự cố theo SLA khẩn cấp, cảnh báo tự động và hồ sơ kiểm định thiết bị định kỳ.
- **Chế Độ Kế Toán & Quản Lý Quỹ:** Phân tách dòng tiền vận hành và quỹ bảo trì, nguyên tắc bất biến chứng từ đã chốt kỳ, sổ cái kế toán Append-Only và đối soát ngân hàng tự động.

---

## PHẦN 2: Lộ Trình Triển Khai Theo Giai Đoạn

```mermaid
graph TD
    Phase0["GIAI ĐOẠN 0: Product Hardening & Real Commercial SaaS (Gói 1-3)"]
    PhaseA["GIAI ĐOẠN A: Dọn Móng Kỹ Thuật (Foundation)"]
    PhaseB["GIAI ĐOẠN B: Đa Tenant & Nền Tảng SaaS (B1, B2)"]
    PhaseC["GIAI ĐOẠN C: Lõi Tài Chính Thương Mại (C1, C2, C3)"]
    PhaseD["GIAI ĐOẠN D: Vận Hành Tòa Nhà Cốt Lõi (D1-D5)"]
    PhaseF["GIAI ĐOẠN F: Hạ Tầng, Tuân Thủ & Pháp Lý (F1, F2)"]
    Pilot["PILOT THỰC TẾ (1-2 Tòa Nhà / Chuỗi Trọ Thật)"]
    PhaseE["GIAI ĐOẠN E: Tính Năng Thông Minh (AI, OCR, IoT)"]

    Phase0 --> PhaseA
    PhaseA --> PhaseB
    PhaseB --> PhaseC
    PhaseC --> PhaseD
    PhaseC --> PhaseF
    PhaseD --> Pilot
    PhaseF --> Pilot
    Pilot --> PhaseE
```

---

### GIAI ĐOẠN 0: Product Hardening & Real Commercial SaaS (Củng Cố Sản Phẩm Thực Tế) - [HOÀN THÀNH 100%]

> **Mục tiêu tối thượng:** Khắc phục triệt để các rủi ro vận hành P0/P1 trước khi đưa ứng dụng vào chung cư thực tế. Tuyệt đối không đánh đồng bản mô phỏng demo với hệ thống thương mại sản xuất.

#### Gói 1: Bảo Mật & Cách Ly Đa Tenant (SEC-01, SEC-02, SaaS-01) - [HOÀN THÀNH 100%]
- [x] **SEC-01. Cách ly Tenant triệt để ở cấp CSDL (PostgreSQL RLS):**
  - Xóa bỏ hoàn toàn các chính sách RLS lỏng lẻo `USING (true)` trên `organizations`, `buildings`, `apartments`, `building_staff`, `maintenance_funds`, `maintenance_fund_transactions`.
  - Thiết lập các hàm bảo mật: `get_user_accessible_organizations()`, `get_user_accessible_buildings()`, `has_building_role()`.
  - Phân quyền theo ngữ cảnh: Cư dân chỉ đọc dữ liệu căn hộ của mình; Nhân viên chỉ thao tác trên tòa nhà được phân công hợp lệ; Không cho phép công ty A xem dữ liệu công ty B.
- [x] **SaaS-01. Mô hình Membership đa tầng (`organization_memberships` & `building_memberships`):**
  - Bổ sung 2 bảng membership đa tầng độc lập với `users.role` toàn cục.
  - Cho phép 1 tài khoản có nhiều vai trò khác nhau tại nhiều tòa nhà (VD: Cư dân ở Tòa 1 nhưng là Kế toán ở Tòa 2).
  - Tự động di chuyển dữ liệu cũ từ `building_staff` và `residents_apartments` sang `building_memberships`.
- [x] **SEC-02. Context-Aware RBAC & RoleGuard tại tầng ứng dụng:**
  - Nâng cấp `PermissionItem.allows(role, buildingRoles: ...)` kiểm tra quyền theo `building_id`.
  - Nâng cấp `RoleGuard(buildingId: ...)` tự động nạp membership qua Riverpod để bảo vệ màn hình quản trị.
  - Đầy đủ test suite: 17/17 tests tự động pass 100%, Static Analysis 0 issues.

#### Gói 2: Tính Toàn Vẹn Tài Chính & Thanh Toán Thật (FIN-01, FIN-02, FIN-03, SEC-04, SEC-05, OPS-FIX) - [HOÀN THÀNH 100%]
- [x] **FIN-01. Khai tử thanh toán giả lập `simulate_unified_payment`:**
  - Vô hiệu hóa RPC giả lập trong production migration (`20261104010000_financial_integrity_and_real_payment.sql`).
  - `PaymentService.pay()` và `createPaymentIntent()` chỉ tạo giao dịch chờ thanh toán (`status = 'pending'`), xuất mã VietQR động Napas 247.
  - Tuyệt đối không tự động chuyển hóa đơn sang `paid` từ phía client.
- [x] **FIN-02. Củng cố Webhook gạch nợ ngân hàng (`process_bank_payment_webhook`):**
  - Khóa bản ghi `FOR UPDATE`, kiểm tra Idempotency Key chống replay attack.
  - Chỉ gạch nợ khi số tiền thực nhận khớp hoặc thừa, xử lý an toàn giao dịch thiếu/thừa/trùng.
- [x] **SEC-04. Bảo mật Sổ Quỹ Bảo Trì 2% (`record_maintenance_fund_transaction`):**
  - Tự động lấy `created_by = auth.uid()`, xác minh quyền kế toán của đúng tòa nhà (`has_building_role`).
  - Thay thế cơ chế sinh số chứng từ `COUNT(*) + 1` bằng PostgreSQL Sequences (`maintenance_fund_pt_seq`, `maintenance_fund_pc_seq`) kết hợp ràng buộc `UNIQUE(building_id, voucher_number)` an toàn chống race condition.
- [x] **OPS-FIX. Khắc phục Fail-Closed khi hủy tiện ích (`AmenityBookingRepository.cancelBooking`):**
  - Loại bỏ hoàn toàn fallback âm thầm cập nhật `cancelled` khi RPC thất bại, đảm bảo giao dịch fail-closed an toàn 100%.

#### Gói 3: Hạ Tầng CI/CD & Làm Sạch Dữ Liệu (INF-01, INF-02) - [HOÀN THÀNH 100%]
- [x] **INF-01. Tự động hóa CI/CD GitHub Actions:**
  - Thiết lập `.github/workflows/ci.yml` tự động chạy `flutter test` và `dart analyze --fatal-infos` trên mỗi commit push lên `main`.
- [x] **INF-02. Tách bạch Seed Data Demo khỏi Production:**
  - Chuyển toàn bộ dữ liệu mẫu (2.45 tỷ đồng, STK demo BIDV) ra file `supabase/seed.sql` độc lập.
  - Ban hành migration `20261104020000_production_clean_seed_separation.sql` gỡ bỏ default hardcode và tạo RPC `onboard_building_commercial_config` có xác thực quyền quản trị và ghi vết `audit_logs`.

---

### GIAI ĐOẠN A: Dọn Móng Kỹ Thuật (Foundation Hardening)
- [x] **A1. Hợp nhất Database:** Rút gọn còn 8 migration chuẩn tiến lên (từ `20261027_01` đến `20261028_03`). Mỗi RPC có một định nghĩa duy nhất.
- [x] **A2. Hợp đồng Client ↔ Server chặt chẽ (Strongly-Typed RPC DTOs & Contract Tests):**
  - Hệ thống DTOs theo Domain (`lib/data/contracts/`):
    - `finance_rpc_contracts.dart`: Quỹ bảo trì (`RecordMaintenanceTransactionDto`), Webhook gạch nợ (`ProcessBankPaymentWebhookDto`), Onboarding cấu hình thương mại (`OnboardBuildingCommercialConfigDto`), Dự báo rủi ro nợ xấu (`CalculateApartmentDebtRiskDto`), Thi hành đôn đốc đa tầng (`ExecuteDunningActionDto`).
    - `booking_rpc_contracts.dart`: Đặt chỗ tiện ích (`BookAmenitySlotDto`), Hủy lịch fail-closed (`CancelAmenityBookingDto`), Check-in tiện ích (`CheckInAmenityBookingDto`), Tình trạng khung giờ (`GetSlotAvailabilityDto`).
    - `operations_rpc_contracts.dart`: AI triage phân công sự cố (`TriageIssueReportDto`), Check-in / check-out khách (`VisitorPassActionDto`), Bưu kiện (`CollectParcelDto`), Phát hiện bất thường công tơ (`DetectMeterAnomalyDto`).
    - `community_rpc_contracts.dart`: Bỏ phiếu biểu quyết số hóa (`SubmitPollVoteDto`), Đồng thuận kiến nghị (`EndorsePetitionDto`).
  - Tiện ích Type-Safe Wrapper & Chuẩn Hóa Lỗi:
    - `RpcContractClient` tự động serialize params có tiền tố `p_*`, parse kết quả strongly-typed, bọc ngoại lệ `RpcContractException` chuẩn mực tiếng Việt.
  - Tích hợp Repositories:
    - Nâng cấp `MaintenanceFundRepository`, `AmenityBookingRepository`, `DebtPredictionRepository` sử dụng DTO Contracts loại bỏ hoàn toàn `Map<String, dynamic>` lỏng lẻo.
  - Chất lượng & Kiểm thử:
    - 18/18 Contract tests tự động kiểm thử 100% schema và serialization hai chiều (`test/contracts/rpc_contracts_test.dart`).
    - Phân tích tĩnh `dart analyze lib test` đạt 0 issues trên toàn bộ dự án.
- [x] **A3. Bảng cấu hình tiền tệ:** `building_fee_configs` theo thời gian, chống hardcode giá.
- [x] **A4. Bảo mật nền tảng (Platform Security, Key Rotation, Signed URLs, Rate-Limiting & MFA):**
  - Quy trình xoay khóa 0-downtime (`docs/security/SUPABASE_KEY_ROTATION.md`):
    - Tài liệu chi tiết 5 bước chuẩn quốc tế xoay JWT Secret và Publishable Key.
    - Cải tiến [`SupabaseConfig`](../lib/core/supabase_config.dart) tự động kiểm tra định dạng JWT / Publishable format và cảnh báo an ninh.
  - Private Storage Buckets & Temporary Signed URLs (`SecureStorageService`):
    - Khởi tạo [`SecureStorageService`](../lib/core/security/secure_storage_service.dart) với cơ chế bảo vệ 100% hình ảnh sự cố và chứng từ biên lai.
    - Tạo Signed URLs có thời hạn ngắn (15–60 phút) kèm cơ chế đệm in-memory cache thông minh tự gia hạn, giảm thiểu tối đa số lần gọi API Supabase.
  - Bộ kiểm soát tốc độ xác thực (`AuthRateLimiter`):
    - Khởi tạo [`AuthRateLimiter`](../lib/core/security/auth_rate_limiter.dart) chống tấn công dò mật khẩu (Brute-Force) và Credential Stuffing (khóa tạm 15 phút sau 5 lần nhập sai).
    - Kiểm soát giãn cách gửi OTP (cooldown 60s) và giới hạn 3 lần nhập sai mã xác thực.
    - Tích hợp trực tiếp vào [`AuthRepository`](../lib/data/repositories/auth_repository.dart).
  - Xác thực 2 yếu tố (MFA / TOTP) cho Ban Quản Lý & Kế Toán:
    - Xây dựng [`MfaService`](../lib/core/security/mfa_service.dart) tương thích Supabase MFA API.
    - Hộp thoại nhập mã TOTP 6 số [`MfaVerificationDialog`](../lib/features/auth/widgets/mfa_verification_dialog.dart) khi đăng nhập tài khoản quản trị.
    - Hộp thoại kích hoạt [`MfaSetupDialog`](../lib/features/auth/widgets/mfa_setup_dialog.dart) sao chép khóa bí mật vào Google/Microsoft Authenticator.
  - Chất lượng & Kiểm thử:
    - 24/24 unit và widget tests tự động pass 100% (`secure_storage_service_test.dart`, `auth_rate_limiter_test.dart`, `mfa_service_test.dart`, `mfa_dialog_test.dart`, `auth_repository_test.dart`).
    - Phân tích tĩnh `dart analyze lib test` đạt 0 issues trên toàn bộ dự án.
- [x] **A5. Chất lượng:** 489 tests tự động, RLS security test, Static Analysis 0 issues.

---

### GIAI ĐOẠN B: Đa Tenant & Nền Tảng SaaS
- [x] **B1. Mô hình dữ liệu:** `organizations`, `buildings`, `apartments`. Thêm bảng `memberships` để 1 user có thể thuộc nhiều tòa/cơ sở với vai trò khác nhau.
- [x] **B2. Onboarding khách hàng:** Bộ công cụ import hàng loạt căn hộ/cư dân/chỉ số điện nước từ Excel kèm validation và báo lỗi từng dòng.
- [x] **B3. Gói dịch vụ & Billing cho khách:** Định giá theo quy mô số căn hộ (dưới 100 / 100–500 / trên 500 căn).
- [x] **B4. Dashboard Web Quản Trị & Trạm Làm Việc Kế Toán:**
  - Bố cục Adaptive Navigation Layout (`AdaptiveManagementScaffold`): Tự động chuyển đổi mượt mà giữa NavigationBar trên thiết bị di động (< 900dp) và Sidebar cố định bên trái (250dp) với nhận diện vai trò Ban Quản Lý trên màn hình máy tính / Web (≥ 900dp).
  - Trạm làm việc Kế toán bảng lớn (`AccountingWebWorkstationScreen`):
    - Dải KPI thời gian thực: Tổng phát hành, Thực thu (kèm tỷ lệ thu hồi %), Chờ thu trong hạn, Nợ quá hạn.
    - Bộ lọc tức thời: Tìm kiếm đa năng (mã căn hộ chuẩn, tên cư dân, mã VietQR), lọc theo kỳ thu (`YYYY-MM`) và trạng thái hóa đơn.
    - Bảng dữ liệu đối soát lớn cuộn 2 chiều: Đầy đủ căn hộ, kỳ thu, tổng tiền, mã VietQR, hạn nộp, ngày thu, chip trạng thái màu ngữ nghĩa tiếng Việt.
    - Thanh công cụ thao tác hàng loạt (Bulk Actions): Chọn nhiều dòng hóa đơn để đôn đốc gửi nhắc nợ tập trung một chạm hoặc hủy chọn.
    - Công cụ xuất Excel (CSV có UTF-8 BOM chuẩn) mở trực tiếp trên Excel tiếng Việt không lỗi font.
  - Tích hợp liền mạch: Route `/management/accounting-workstation`, tab "Đối soát" trên thanh điều hướng và lối tắt thao tác nhanh "Bàn kế toán" tại Dashboard BQL.

---

### GIAI ĐOẠN C: Lõi Tài Chính Đạt Chuẩn Thương Mại (Trọng Tâm Bán Hàng)
- [x] **C1. Sổ cái kế toán thật (`ledger_entries`):**
  - Bút toán sổ chi tiết công nợ từng căn hộ Append-Only (`apartment_ledger_entries`), tự động tính `balance_after` tức thời (DEBIT phát sinh, CREDIT thu tiền, CREDIT_NOTE giảm nợ, DEBIT_NOTE truy thu, REFUND hoàn tiền).
  - Phiếu điều chỉnh công nợ chính quy (`credit_notes` mã `CN-YYYYMM-XXXXX`) có căn cứ kiểm toán thay vì sửa đè hóa đơn.
  - Hóa đơn đã phát hành/thanh toán hoặc trong kỳ kế toán đã đóng mang tính bất biến (Trigger DB `trg_enforce_invoice_immutability` chặn sửa `total_amount` và chặn `DELETE`).
  - Chốt kỳ kế toán (`accounting_periods` & RPC `close_accounting_period`), khóa sổ mọi thay đổi dữ liệu cũ.
  - Chuẩn hóa 100% hiển thị thời gian (`dd/MM/yyyy HH:mm`), kỳ kế toán (`Tháng MM/yyyy`) và tiền tệ (`#,##0 đ`) cho người Việt.
  - UI `ApartmentLedgerScreen` (BQL) xem thẻ số dư, danh sách bút toán, lập phiếu điều chỉnh; UI `ResidentLedgerHistorySheet` (Cư dân) tra cứu minh bạch lịch sử đối soát công nợ.
- [x] **C2. Engine tính phí đa dạng:**
  - Bảng chính sách `fee_tier_policies` với RLS bảo mật & RPCs tính toán chính xác trên Supabase/PostgreSQL.
  - Điện sinh hoạt EVN 6 bậc lũy tiến chuẩn Quyết định Bộ Công Thương (1.893 đ -> 3.302 đ/kWh), tự động phân bổ sản lượng theo từng nấc thang.
  - Nước sinh hoạt theo định mức nhân khẩu (4 m³/người/tháng, nấc trong định mức 8.500 đ, vượt định mức đến 1.5x giá 12.000 đ, vượt trên 1.5x giá 18.000 đ).
  - Phân bổ phí gửi xe pro-rata theo ngày lẻ khi đăng ký giữa kỳ dựa trên số ngày thực tế trong tháng (`days_used / days_in_month`).
  - Lãi phạt trễ hạn tự động (0.05%/ngày tương đương 18.25%/năm) sau 3 ngày ân hạn theo quy chế quản lý vận hành.
  - Data model Dart (`FeeTierPolicyModel`, `TieredCalculationResultModel`) & Helper tính toán offline fallback `UtilityFeeCalculator` đảm bảo hoạt động liên tục ngay cả khi mất kết nối mạng.
  - UI Cư dân: Hộp thoại `TieredFeeBreakdownDialog` phân rã chi tiết bậc thang điện/nước trực quan kèm thanh phân bổ %, chip nhận diện phí xe theo ngày lẻ pro-rata, banner cảnh báo và tính toán lãi phạt trễ hạn tức thời trên thẻ hóa đơn.
  - UI Ban Quản Lý: Màn hình `FeePolicyManagementScreen` quản lý danh mục biểu phí đa dạng và `QuickFeeCalculatorSheet` mô phỏng/tính nhanh 4 loại biểu phí tương tác trực tiếp.
- [x] **C3. Thanh toán trực tuyến thật:**
  - Tích hợp VietQR động (chuẩn Napas 247) theo từng hóa đơn với `payment_code` ngắn gọn duy nhất (`INVYYMMxxxxxx`).
  - Webhook tự động gạch nợ `process_bank_payment_webhook(p_payload JSONB)` (Idempotency key, khóa bản ghi `FOR UPDATE`, xử lý nộp thừa/thiếu/trùng).
  - Tự động gạch nợ `status = 'paid'`, cấp biên lai điện tử, kích hoạt nhật ký kiểm toán bất biến và bắn thông báo tức thời tới cư dân.
  - UI `UnifiedPaymentSheet` & `ResidentInvoiceDetailScreen`: Realtime listener tự động chuyển sang biên lai thành công khi nhận được webhook, nút sao chép STK/Nội dung/Số tiền.
- [x] **C4. Hóa đơn điện tử & Chứng từ:**
  - CSDL & RPC: Cột `lookup_code` duy nhất cho mọi hóa đơn/biên lai (`INV-YYYYMM-XXXXX`), trigger tự động sinh mã và RPC `verify_document_lookup` tra cứu an toàn trực tuyến.
  - Bộ máy PDF vector `DocumentPdfBuilder` (chuẩn `pdf` & `printing`), nhúng font Unicode tiếng Việt Google Fonts với cơ chế fallback tự động thích ứng.
  - Hỗ trợ 3 mẫu chứng từ xuất xưởng:
    1. Hóa đơn dịch vụ A4 (bảng phí chi tiết, phân rã bậc thang, tổng tiền bằng số & bằng chữ tiếng Việt, mã VietQR nộp tiền hoặc mã QR tra cứu).
    2. Biên lai thu tiền điện tử A4 (thông tin đối soát ngân hàng, mã giao dịch, thời gian thu tiền `dd/MM/yyyy HH:mm:ss`, con dấu mộc số điện tử đỏ vector *"ĐÃ THU TIỀN"* của Ban Quản Lý).
    3. Phiếu in nhiệt cuộn 80mm (Thermal POS Roll) cho máy in hóa đơn quầy thu ngân / lễ tân.
  - Tiện ích `VietnameseCurrencyTextFormatter` đọc chính xác số tiền thành chữ tiếng Việt chuẩn mực.
  - Giao diện: Màn hình xem trước `DocumentPreviewScreen` (in trực tiếp qua AirPrint/Wifi/Bluetooth, lưu file PDF, chia sẻ qua Zalo/Email), màn hình tra cứu đối soát công khai `DocumentLookupScreen`, tích hợp nút xuất PDF trên cả màn hình cư dân và ban quản lý.
- [x] **C5. Quỹ bảo trì 2%:** Bảng sổ cái `maintenance_fund_ledger` tách biệt với quỹ vận hành, theo dõi lãi ngân hàng và giải ngân sửa chữa lớn.
- [x] **C6. Báo cáo tài chính & Tuổi nợ:**
  - CSDL & RPC: RPC PostgreSQL `get_financial_aging_report(p_building_id, p_period)` gom nhóm và tính toán tức thời 4 xô tuổi nợ (`0-30 ngày`, `31-60 ngày`, `61-90 ngày`, `>90 ngày`), tỷ lệ thu hồi phân bổ theo Block, và danh sách căn hộ nợ đọng có rủi ro cao nhất kèm số ngày quá hạn và tiền nợ.
  - Tầng Dữ liệu: Data models strongly-typed (`FinancialAgingReportModel`, `DebtAgingBucketModel`, `DebtorApartmentModel`, `BlockCollectionRateModel`), `AccountingRepository` tích hợp cơ chế tính toán offline fallback tự động, Provider `financialAgingReportProvider` hỗ trợ lọc theo kỳ thu và xô nợ.
  - Xuất dữ liệu Excel: Mở rộng `ExcelExportHelper.exportAgingReport` tạo file `.xlsx` gồm 2 trang tính (Sheet 1: Tổng quan KPI & Phân tích 4 xô tuổi nợ; Sheet 2: Danh sách chi tiết con nợ phục vụ đối soát, kiểm toán và báo cáo Ban Quản Trị).
  - Giao diện Ban Quản Lý: Màn hình quản trị `FinancialReportScreen` (4 thẻ KPI dòng tiền, thanh đo tỷ lệ thu hồi %, bộ lọc chip xô nợ tương tác trực tiếp, danh sách căn hộ nợ đọng có nút "Nhắc nợ nhanh" và liên kết điều hướng sang Sổ cái căn hộ `ApartmentLedgerScreen`).

---

### GIAI ĐOẠN D: Vận Hành Tòa Nhà Cốt Lõi (Core Operations)
- [x] **D1. Cư dân & Hợp đồng:**
  - CSDL & Migration: Bổ sung các trường quản lý hợp đồng thuê (`start_date`, `end_date`, `deposit_amount`, `contract_number`, `status`, `termination_date`, `handover_notes`) vào bảng `residents_apartments`; tạo bảng mã mời `apartment_invitations` có cơ chế tự hủy hết hạn (`expires_at`, `max_uses`, `used_count`).
  - RPCs PostgreSQL bảo mật: `create_apartment_invitation`, `accept_apartment_invitation` (kích hoạt cư dân/khách thuê tự phục vụ vào căn hộ), và `terminate_resident_stay` (kết thúc lưu trú có lưu vết vĩnh viễn, bảo toàn lịch sử công nợ).
  - Tầng dữ liệu & Provider: Models `ResidentLeaseContractModel`, `ApartmentInvitationModel`; Repository `ResidentLifecycleRepository` tích hợp cơ chế offline fallback engine, Provider `apartmentContractsProvider` và `apartmentInvitationsProvider`.
  - Giao diện Ban Quản Lý:
    - Hộp thoại tạo mã mời `CreateApartmentInvitationSheet`: Sinh mã QR đồ họa, mã chữ 8 ký tự, cấu hình thời hạn hiệu lực (24h/48h/72h/7 ngày) và vai trò được mời (chủ hộ / thành viên / khách thuê).
    - Bảng quản lý hợp đồng `ApartmentContractSheet`: Xem danh sách cư dân hiện tại/lịch sử lưu trú, số hợp đồng, tiền cọc đã giữ, nút xác nhận kết thúc lưu trú kèm biên bản ghi chú bàn giao & hoàn cọc.
  - Giao diện Cư Dân:
    - Hộp thoại `AcceptInvitationDialog`: Nhập mã mời tự phục vụ (hoặc quét QR) kích hoạt tức thời quyền truy cập căn hộ không cần chờ duyệt thủ công.
  - Tích hợp luồng nghiệp vụ:
    - Màn hình Quản lý Căn hộ (`ApartmentManagementScreen`): Nút "Mã mời" và "Hợp đồng & Lưu trú" trực tiếp trong modal chi tiết căn hộ.
    - Màn hình Cư dân xin liên kết (`LinkRequestScreen`): Nút "Gia nhập bằng mã mời (Tự phục vụ)" mở hộp thoại kích hoạt một chạm.
    - Resident 360 (`Resident360DetailSheet`): Lối tắt "Xem hợp đồng & lưu trú" tra cứu nhanh tình trạng hợp đồng và tiền cọc từng căn hộ liên kết.
- [x] **D2. Phương tiện & Bãi xe (Parking Operations):**
  - CSDL & Migration:
    - Bảng `parking_slots` quản lý ô đỗ hầm theo Zone (`B1`, `B2`), phân loại ô tô/xe máy, gắn căn hộ và biển số xe cố định.
    - Bảng vé xe vãng lai `visitor_parking_tickets` mã `TKT-YYYYMM-XXXXX` kèm chuỗi `qr_payload` vector và lưu vết thời gian check-in/check-out.
    - RPCs PostgreSQL: `get_parking_capacity_stats` (thống kê sức chứa hầm thời gian thực: tổng ô, đã đỗ, còn trống cho ô tô/xe máy/khách), `calculate_visitor_parking_fee` (tính cước đỗ xe theo giờ lũy tiến & phụ thu qua đêm), `checkout_visitor_ticket` (chuyển trạng thái hoàn tất, ghi nhận phương thức thanh toán VietQR/tiền mặt).
  - Tầng Dữ liệu & Provider:
    - Models strongly-typed: `ParkingSlotModel`, `VisitorParkingTicketModel`, `ParkingCapacityStatsModel`.
    - `ParkingRepository` tích hợp engine offline-fallback tự động mô phỏng 50 ô đỗ mẫu tầng B1/B2 và các vé xe vãng lai hoạt động độc lập ngay cả khi mất mạng.
    - Providers: `parkingSlotsProvider`, `parkingCapacityStatsProvider`, `activeVisitorTicketsProvider`.
  - Giao diện Ban Quản Lý & Bảo Vệ (`ParkingManagementScreen`):
    - Dải KPI sức chứa thời gian thực: Ô tô hầm, Xe máy hầm, Xe vãng lai trong bãi.
    - Tab 1 - Sơ đồ Ô đỗ (Floor Plan): Grid trực quan các ô B1/B2, chip trạng thái Còn trống / Đã đỗ / Bảo trì, thao tác "Gán xe" cho căn hộ và "Giải phóng" ô đỗ một chạm.
    - Tab 2 - Trạm soát vé cổng (Gate Workstation): Check-in xe vào tạo vé và hiển thị mã QR vé, Check-out xe ra tự động tính cước theo giờ, tích hợp mã VietQR Napas 247 cho khách quét trả tiền tức thời.
  - Tích hợp luồng Cư dân:
    - Màn hình Phương tiện cư dân (`VehicleManagementScreen`): Tự động nhận diện và hiển thị huy hiệu vị trí ô đỗ cố định dưới hầm (VD: `Vị trí ô đỗ: P-B1-01 (Tầng B1)`).
    - Lối tắt điều hướng "Bãi xe" trực tiếp từ Dashboard BQL và Menu "Tất cả thao tác quản trị".
- [x] **D3. Sự cố Kỹ Thuật, Cảnh Báo SLA Đa Tầng, Phân Công Chuyên Môn & Quản Lý Vật Tư Tiêu Hao:**
  - Cơ sở dữ liệu & Business Triggers (`20261102020000_issue_sla_and_materials.sql`):
    - Cột SLA và phân loại chuyên môn (`category`: điện, nước, thang máy, PCCC, xây dựng, khác) trên `issue_reports`.
    - Trigger `trg_calculate_issue_sla_deadline` tự động ấn định hạn chót xử lý theo mức độ khẩn cấp (Khẩn cấp: 2h, Cao: 8h, Bình thường: 24h, Thấp: 72h).
    - Danh mục kho vật tư kỹ thuật `maintenance_materials` (đơn vị tính, tồn kho, định mức tối thiểu, đơn giá xuất kho).
    - Bảng nhật ký sử dụng vật tư `issue_materials` liên kết trực tiếp với sự cố và cờ `is_chargeable` (tính phí căn hộ hoặc tòa nhà đài thọ).
    - 3 RPCs PostgreSQL: `get_issue_sla_stats` (KPI SLA thời gian thực), `record_issue_materials_usage` (tự động trừ tồn kho và ghi nhật ký), `charge_issue_materials_to_invoice` (kết chuyển chi phí vật tư vào hóa đơn kế tiếp).
  - Tầng Dữ Liệu & Fallback Engine:
    - 3 Data models Dart: `MaintenanceMaterialModel`, `IssueMaterialUsageModel`, `IssueSlaStatsModel` và mở rộng `IssueModel` với các getters SLA động (`isSlaBreached`, `isSlaWarning`, `slaRemainingFormatted`, `categoryDisplayName`).
    - `MaterialRepository` tích hợp Offline Fallback Engine 10 vật tư thiết yếu và tính toán SLA fallback mượt mà khi mất kết nối mạng.
  - Giao diện Ban Quản Lý:
    - Màn hình Xử lý sự cố (`IssueManagementScreen`): Dải KPI SLA thời gian thực (Đúng hạn, Sắp trễ <2h, Trễ SLA), chip Chuyên môn và đếm ngược SLA đổi màu ngữ nghĩa trên thẻ sự cố.
    - Hộp thoại nghiệm thu & xuất kho vật tư (`ResolveIssueMaterialsSheet`): Chọn vật tư tiêu hao từ kho, chỉnh số lượng, kiểm tra tồn kho, đánh dấu tính phí cư dân, bắt buộc chụp ảnh nghiệm thu hoàn thành.
    - Màn hình Quản lý kho vật tư kỹ thuật (`MaintenanceMaterialsScreen`): Danh mục vật tư theo chuyên môn, cảnh báo sắp hết hàng (< định mức an toàn) và hộp thoại nhập kho nhanh.
    - Lối tắt điều hướng "Kho vật tư" trên Dashboard BQL và menu "Tất cả thao tác quản trị".
  - Giao diện Cư Dân:
    - Màn hình Gửi phản ánh (`CreateIssueScreen`): Dropdown chọn chuyên môn sự cố và chọn mức độ khẩn cấp kèm banner cam kết thời gian SLA minh bạch.
    - Màn hình Chi tiết sự cố (`IssueDetailScreen`): Header hiển thị chip chuyên môn & đếm ngược SLA, dải thẻ đối soát vật tư kỹ thuật đã sử dụng (đơn giá, số lượng, thành tiền, ghi chú, tính phí căn hộ hay BQL bảo dưỡng, tổng tính vào hóa đơn kỳ tới).
- [x] **D4. Tiện ích & Waitlist FIFO:** Đặt chỗ, hàng đợi First-In-First-Out, tự hủy hoàn cọc và đôn người trong danh sách chờ.
- [x] **D5. Thông báo đa kênh & Triggers:** Triggers tự động hóa thông báo, CDC Realtime Stream đẩy Heads-up notification, quét nhắc nợ định kỳ.
- [x] **D6. An ninh & Khách (Visitor Access & Front-Desk Parcel Hub):**
  - Cơ sở dữ liệu & Migration (`20261103010000_visitor_and_parcel_hub.sql`):
    - Bảng `visitor_access_passes`: Mã vé `VP-YYYYMM-XXXXX`, mã QR payload bảo mật, thông tin khách (tên, SĐT, biển số xe, phương tiện), thời gian dự kiến đến/rời đi, trạng thái (`pending`, `checked_in`, `checked_out`, `cancelled`, `expired`).
    - Bảng `parcels`: Mã kiện `PCL-YYYYMM-XXXXX`, căn hộ, người nhận, hãng vận chuyển (SPX, GHTK, GHN, Viettel Post...), mã vận đơn, vị trí kệ lưu trữ, mã PIN nhận hàng 6 số ngẫu nhiên, trạng thái (`arrived`, `collected`, `returned`).
    - 4 RPCs PostgreSQL: `check_in_visitor_pass` (quét mã QR/nhập mã vé check-in), `check_out_visitor_pass` (ghi nhận khách rời đi), `collect_parcel` (đối soát mã PIN bảo mật 6 số và bàn giao cho cư dân), `get_front_desk_stats` (KPI sảnh lễ tân thời gian thực).
  - Tầng Dữ liệu & Fallback Engine:
    - 3 Data models Dart strongly-typed: `VisitorPassModel`, `ParcelModel`, `FrontDeskStatsModel` kèm logic kiểm tra lưu kho quá hạn (`isOverdueStorage > 3 ngày`).
    - `FrontDeskRepository` tích hợp Offline Fallback Engine với bộ dữ liệu mẫu đa dạng và các Riverpod providers: `frontDeskRepositoryProvider`, `visitorPassesProvider`, `parcelsProvider`, `residentVisitorPassesProvider`, `residentParcelsProvider`, `frontDeskStatsProvider`.
  - Giao diện Ban Quản Lý (`FrontDeskWorkstationScreen`):
    - Dải KPI sảnh thời gian thực: Khách dự kiến hôm nay, Khách đang trong tòa nhà, Kiện hàng chờ nhận, Kiện hàng lưu kho quá hạn (> 3 ngày cảnh báo đỏ).
    - Tab 1 - Quản lý Khách vào ra: Tìm kiếm đa năng (mã vé, họ tên khách, biển số, mã căn), lọc trạng thái, thao tác Quét QR / Check-in và Check-out trực tiếp.
    - Tab 2 - Trạm Bưu Kiện Lễ Tân: Danh sách kiện hàng tại sảnh, bộ lọc hãng vận chuyển & vị trí kệ, nút "Tiếp nhận kiện mới" (`ReceiveParcelSheet`) chọn căn hộ, hãng xe, mã vận đơn, vị trí kệ; nút "Bàn giao cho cư dân" (`HandoverParcelDialog`) bắt buộc đối soát mã PIN 6 số.
    - Lối tắt điều hướng "Lễ tân" trên Dashboard BQL và menu "Tất cả thao tác quản trị".
  - Giao diện Cư Dân (`ResidentVisitorParcelScreen`):
    - Tab 1 - Khách viếng thăm: Danh sách khách đã mời, nút "Đón khách mới" (`CreateVisitorPassSheet`), xem mã QR vé đồ họa khổ lớn (`VisitorPassQrSheet`) kèm nút sao chép mã vé để cư dân gửi qua Zalo/SMS cho người thân, bạn bè, shipper.
    - Tab 2 - Bưu kiện của tôi: Danh sách kiện hàng đã giao đến sảnh kèm vị trí kệ lưu trữ và **KHUNG MÃ PIN NHẬN HÀNG 6 SỐ NỔI BẬT** để cư dân đọc cho lễ tân nhận hàng.
    - Thẻ tiện ích "Đón khách & Bưu kiện" trên màn hình chính cư dân (`ResidentHomeScreen`).
  - Chất lượng & Kiểm thử:
    - 22/22 unit & integration tests tự động pass 100%.
    - Phân tích tĩnh `dart analyze` toàn bộ dự án đạt 0 issues.
    - Đồng bộ Knowledge Graph (8.881 nodes, 12.518 edges).
- [x] **D7. Biểu Quyết Điện Tử & Kiến Nghị Cộng Đồng (Digital Voting, AGM & Resident Petitions):**
  - Cơ sở dữ liệu & Migration (`20261103020000_digital_voting_and_petitions.sql`):
    - Bảng `polls`: Mã đợt `POLL-YYYYMM-XXXXX`, tiêu đề, mô tả, phân loại chuyên mục (Hội nghị chung cư, Tài chính, Bảo trì, Nội quy, Chung), hình thức tính quyền biểu quyết (`per_apartment` - "1 Căn hộ = 1 Phiếu", `by_area` - "Theo diện tích sở hữu m²" theo Điều 102 Luật Nhà ở 2023), hình thức lựa chọn (`single_choice`, `multiple_choice`, `yes_no_abstain`), tỷ lệ tham gia tối thiểu (`min_participation_rate`), tỷ lệ tán thành để thông qua (`required_approval_rate`), thời hạn bắt đầu/kết thúc.
    - Bảng `poll_options`: Danh sách các phương án biểu quyết, thứ tự hiển thị.
    - Bảng `poll_votes`: Phiếu bầu bất biến của từng căn hộ (`UNIQUE(poll_id, apartment_id)`), trọng số biểu quyết tính theo diện tích $m^2$ hoặc 1.0, trigger DB ngăn chặn sửa/xóa phiếu khi cuộc biểu quyết đã kết thúc.
    - Bảng `resident_petitions`: Mã kiến nghị `PET-YYYYMM-XXXXX`, tiêu đề, nội dung, phân loại (An ninh, Vệ sinh, Tiện ích, Tiếng ồn, Chung), số lượng căn hộ đồng thuận (`endorsement_count`), trạng thái (`pending`, `acknowledged`, `in_progress`, `resolved`, `rejected`), phản hồi chính thức của BQL (`official_response`).
    - Bảng `petition_endorsements`: Lượt bấm đồng thuận của các căn hộ (`UNIQUE(petition_id, apartment_id)`).
    - 4 RPCs PostgreSQL: `submit_poll_vote` (ghi nhận phiếu biểu quyết), `get_poll_results` (thống kê tỷ lệ tham gia %, tỷ lệ từng option %, kiểm tra đạt túc số theo luật), `endorse_petition` (ghi nhận căn hộ đồng thuận), `update_petition_response` (BQL phản hồi chính thức và cập nhật tiến độ).
  - Tầng Dữ liệu & Fallback Engine:
    - 3 Data models Dart strongly-typed: `PollModel`, `PollResultModel`, `PetitionModel`.
    - `CommunityRepository` tích hợp Offline Fallback Engine với bộ dữ liệu mẫu đa dạng và các Riverpod providers: `communityRepositoryProvider`, `pollsProvider`, `pollResultsProvider`, `petitionsProvider`, `communityStatsProvider`.
  - Giao diện Ban Quản Lý (`CommunityManagementScreen`):
    - Dải KPI cộng đồng thời gian thực: Biểu quyết đang mở, Tổng cuộc biểu quyết, Kiến nghị chờ xử lý, Kiến nghị đã giải quyết.
    - Tab 1 - Quản lý Biểu Quyết: Danh sách các cuộc biểu quyết, nút tạo biểu quyết mới (`CreatePollSheet`), xem báo cáo kết quả chi tiết từng phương án kèm thanh tiến trình % trực quan (`PollResultDialog`).
    - Tab 2 - Xử lý Kiến Nghị: Lọc trạng thái, xem nội dung kiến nghị và số lượng căn hộ ủng hộ, nút "Phản hồi & Xử lý" (`RespondPetitionDialog`) cập nhật phản hồi chính thức.
    - Lối tắt điều hướng "Cộng đồng" trên Dashboard BQL và menu "Tất cả thao tác quản trị".
  - Giao diện Cư Dân (`ResidentCommunityScreen`):
    - Tab 1 - Biểu quyết & Khảo sát: Danh sách các cuộc biểu quyết, tham gia bỏ phiếu điện tử (`VotePollSheet`), xem kết quả phân bổ % trực quan.
    - Tab 2 - Ý kiến & Kiến nghị: Danh sách kiến nghị của cộng đồng cư dân, nút bấm "Đồng thuận" (`👍 28 đồng thuận`), nút "Gửi kiến nghị mới" (`CreatePetitionSheet`).
    - Thẻ dịch vụ "Biểu quyết & Ý kiến" trên màn hình chính cư dân (`ResidentHomeScreen`).
  - Chất lượng & Kiểm thử:
    - 20/20 unit & integration tests tự động pass 100%.
    - Phân tích tĩnh `dart analyze` toàn bộ dự án đạt 0 issues.
    - Đồng bộ Knowledge Graph (9.167 nodes, 13.084 edges).
- [x] **D8. Phân quyền chi tiết & Ủy quyền vai trò:** Ủy quyền có thời hạn (`role_delegations`), RPC `get_effective_user_role` kiểm tra quyền động.

---

### GIAI ĐOẠN E: Tính Năng Thông Minh (AI, OCR & Tối Ưu)
- [x] **E1. OCR Đồng hồ điện nước thực tế & Cảnh báo bất thường:** Thuật toán OCR bóc tách công tơ điện cơ/điện tử & đồng hồ nước (`UtilityMeterOcrEngine`), tính điểm tin cậy OCR, engine phát hiện tiêu thụ bất thường (`UtilityAnomalyDetector`) gắn cờ chỉ số lùi, tăng vọt > 50% hoặc nhảy vọt cực đại > 2.5x so với mức trung bình kèm hộp thoại xác nhận và tab lọc bất thường cho Ban Quản Lý.
- [x] **E2. AI Phân Loại Sự Cố & Tự Động Gán Kỹ Thuật Viên (Smart Issue Triage & Auto-Assignment):**
  - Engine ngữ nghĩa tiếng Việt `IssueSmartTriageEngine`: Nhận diện 6 chuyên môn kỹ thuật (`electrical`, `plumbing`, `elevator`, `fire_safety`, `construction`, `other`), tính toán độ tin cậy ngữ cảnh, phân biệt tinh tế giữa cháy bóng đèn thông thường (Điện - thường) và chập cháy nổ/khói khét (PCCC/Điện - khẩn cấp), nhận diện tình huống nguy hiểm khẩn cấp (`isHazardous`).
  - Migration CSDL & RPC Auto-Assignment PostgreSQL (`20261103040000_issue_smart_triage_and_auto_assign.sql`):
    - Bổ sung các cột AI Triage vào `issue_reports`: `ai_category_confidence`, `ai_suggested_category`, `ai_suggested_priority`, `ai_triage_reason`, `is_hazardous`, `auto_assigned`.
    - RPC `triage_and_auto_assign_issue(p_issue_id, p_auto_assign)`: Tự động phân loại sự cố và thực hiện phân bổ cân bằng tải (load-balancing) cho KTV phù hợp chuyên môn đang có ít sự cố mở nhất.
  - Tầng Dữ liệu & Repository:
    - Mở rộng `IssueModel`: bổ sung các trường AI Triage, `isHazardous`, `autoAssigned`, các getters hiển thị tiếng Việt và khôi phục toàn vẹn các getters SLA.
    - Cập nhật `IssueRepository`: hỗ trợ lưu trữ metadata AI Triage khi tạo phản ánh và cung cấp method `autoAssignIssue(issueId)`.
  - Giao diện Cư Dân & Ban Quản Lý:
    - `CreateIssueScreen`: Gợi ý chuyên môn & mức ưu tiên 1 chạm thời gian thực khi gõ mô tả, banner cảnh báo khẩn cấp màu đỏ nổi bật kèm nút gọi ngay Hotline Ban Quản Lý (24/7) khi phát hiện sự cố nguy hiểm.
    - `IssueManagementScreen`: Huy hiệu màu đỏ `NGUY HIỂM` trên thẻ sự cố khẩn cấp, chip tím `AI: Chuyên môn (XX%)` trên từng thẻ sự cố, nút hành động một chạm "Gán theo AI" tự động gán KTV theo thuật toán cân bằng tải.
  - Chất lượng & Kiểm thử:
    - 17/17 unit & widget tests E2 tự động pass 100%.
    - Phân tích tĩnh `dart analyze` toàn bộ dự án đạt 0 issues.
- [x] **E3. Dự Báo Nợ Xấu & Nhắc Nợ Thông Minh (Smart Debt Prediction & Multi-Tier Dunning Strategy):**
  - Cơ sở dữ liệu & Phân tích định lượng (`20261104030000_debt_prediction_and_dunning.sql`):
    - Bảng `debt_risk_scores`: Điểm rủi ro nợ xấu từ 0 đến 100 điểm, phân cấp rủi ro (`low`, `medium`, `high`), số ngày quá hạn, số tiền nợ, lịch sử nộp chậm, tầng đôn đốc đề xuất (`tier_1`, `tier_2`, `tier_3`), các yếu tố rủi ro JSONB (`risk_factors`), thiết lập RLS cách ly tenant theo `building_memberships`.
    - Bảng nhật ký `dunning_actions`: Lưu vết toàn bộ lịch sử đôn đốc nợ đa tầng của tòa nhà kèm người thực hiện, thời gian và trạng thái.
    - 3 RPCs PostgreSQL:
      - `calculate_apartment_debt_risk`: Thuật toán định lượng rủi ro nợ xấu 3 trọng số (Số ngày quá hạn: 40%, Tỷ lệ nợ / Phí trung bình: 35%, Lịch sử thanh toán muộn: 25%), tự động gán tầng đôn đốc và cảnh báo quá hạn nặng > 45 ngày.
      - `get_building_debt_radar`: Radar thời gian thực toàn bộ căn hộ trong tòa nhà kèm dải KPI tổng hợp (Căn hộ rủi ro cao, nợ quá hạn, nợ khó đòi).
      - `execute_dunning_action`: Ghi nhật ký đôn đốc và tự động bắn thông báo tức thời tới cư dân căn hộ.
  - Tầng Dữ liệu & Offline-First Fallback Engine:
    - 3 Data models Dart strongly-typed: `DebtRiskScoreModel`, `DebtRadarKpiModel`, `DunningActionModel`.
    - `DebtPredictionEngine`: Logic định lượng rủi ro nợ xấu thuần Dart (zero-network dependency) hỗ trợ tính toán tức thời khi mất kết nối.
    - `DebtPredictionRepository`: Tích hợp Supabase RPC và Fallback Engine với bộ dữ liệu mẫu đa dạng khi offline.
    - Riverpod Providers: `debtPredictionRepositoryProvider`, `buildingDebtRadarProvider(buildingId)`, `debtRiskFilterProvider`, `filteredDebtRiskApartmentsProvider`.
  - Giao diện Ban Quản Lý (Web Workstation & Mobile App):
    - Màn hình Báo cáo tài chính (`FinancialReportScreen`): Nâng cấp thanh điều hướng TabBar 2 tab ("Tuổi nợ & Dòng tiền" và "Radar Rủi ro nợ AI").
    - Tab "Radar Rủi Ro Nợ AI" (`DebtRiskRadarTab`): Dải KPI rủi ro nợ xấu thời gian thực, thanh tìm kiếm đa năng & chip bộ lọc cấp độ rủi ro, thẻ căn hộ hiển thị điểm số rủi ro AI đổi màu ngữ nghĩa, chip yếu tố rủi ro và nút hành động đôn đốc.
    - Hộp thoại đôn đốc đa tầng (`ExecuteDunningDialog`): Tự động chọn tầng theo đề xuất AI, cung cấp sẵn 3 mẫu văn bản tiếng Việt chuẩn mực theo nấc (Nhắc nhở lịch sự / Cảnh báo tài chính & tính lãi phạt / Tạm ngừng dịch vụ tiện ích bổ sung & chuyển Ban Quản Trị xử lý).
  - Chất lượng & Kiểm thử:
    - 16/16 unit, integration & widget tests E3 tự động pass 100%.
    - Phân tích tĩnh `dart analyze lib test` toàn bộ dự án đạt 0 issues.

---

### GIAI ĐOẠN F: Hạ Tầng, Tuân Thủ & Vận Hành
- [x] **F1. Hạ tầng môi trường tách bạch & Giám sát vận hành thời gian thực (Dev / Staging / Production & Alerting):**
  - Cấu hình đa môi trường chuẩn 12-Factor (AppEnvironment):
    - Hỗ trợ 3 môi trường phân tách tuyệt đối: dev, staging, prod cùng các file mẫu chuẩn .env.development.example, .env.staging.example, .env.production.example.
    - Cơ chế nạp đa tầng: Ưu tiên cờ biên dịch compile-time --dart-define=APP_ENV=..., kết hợp flutter_dotenv và tự động fallback.
    - Phân quyền tính năng theo môi trường: Tự động tắt verbose debug logging trên Production, bảo vệ chống rò rỉ dữ liệu nhạy cảm.
  - Dịch vụ Cảnh báo Vận hành & Giám sát Uptime (OperationalAlertService):
    - Tích hợp 2 kênh thông báo sự cố tức thời: Telegram Bot API (HTML message) và Slack/Discord Incoming Webhook (Rich JSON blocks).
    - Phân cấp sự cố nghiêm ngặt (AlertSeverity): INFO, WARNING, CRITICAL (P0: Lỗi quỹ bảo trì, Lỗi cổng thanh toán ngân hàng, Tấn công Brute-force).
    - Cơ chế chống bão cảnh báo (Throttling / Debouncing): Khóa lặp tối thiểu 60s cho các lỗi trùng cụm, bảo vệ kênh liên lạc không bị nghẽn tin nhắn.
    - Đo độ trễ & Kiểm tra sức khỏe kết nối CSDL Supabase (checkHealthStatus).
    - Riverpod Provider: operationalAlertServiceProvider.
  - Chất lượng & Kiểm thử:
    - 13/13 unit tests tự động pass 100% (app_environment_test.dart, operational_alert_service_test.dart).
    - Phân tích tĩnh dart analyze lib test đạt 0 issues trên toàn bộ dự án.
- [x] **Tuân thủ pháp lý & Bảo mật:** Nhật ký kiểm toán bất biến (`audit_logs` Append-Only, tự động ghi log qua Triggers hóa đơn/thẻ xe/ủy quyền).
- [x] **F3. Offline-First & Hàng Đợi Đồng Bộ Bền Vững (Persistent Sync Queue & Resilience):**
  - Lưu trữ bền vững (`OfflineSyncQueueStorage`):
    - Hàng đợi mutation bất đồng bộ lưu qua `SharedPreferences`, bảo toàn trạng thái khi ứng dụng bị tắt hoặc khởi động lại.
    - Cơ chế chống lặp tác vụ (`idempotencyKey`), FIFO ordering đảm bảo toàn vẹn nghiệp vụ.
  - Quản lý đồng bộ & Phục hồi lỗi mạng (`OfflineSyncManager`):
    - Quản lý trạng thái mạng (`SyncState`: `isOnline`, `isSyncing`, `pendingCount`, `lastSyncAt`).
    - Tự động kích hoạt đồng bộ khi có kết nối trở lại (`setOnlineStatus`).
    - Cơ chế Exponential Backoff & Retry giới hạn 3 lần khi gặp sự cố ngắt quãng mạng, tự động fail-closed tạm dừng hàng đợi tránh nghẽn.
    - Riverpod Providers (`syncQueueStorageProvider`, `offlineSyncManagerProvider`, `syncStateStreamProvider`).
  - Trải nghiệm giao diện (`SyncStatusBar`):
    - Thanh thông báo trạng thái đồng bộ thông minh, tự động ẩn khi online và không còn tác vụ chờ.
    - 3 trạng thái trực quan: Ngoại tuyến (Offline cảnh báo màu cam kèm số tác vụ đang chờ và nút "Đồng bộ ngay"), Đang đồng bộ (Syncing màu xanh dương kèm spinner quay và thông báo đang gửi dữ liệu), Thành công (Success xanh lá cây thông báo dữ liệu đã lưu).
    - Tích hợp trực tiếp trên đỉnh giao diện Dashboard Ban Quản Lý (`ManagementHomeScreen`) và Cư Dân (`ResidentHomeScreen`).
  - Chất lượng & Kiểm thử:
    - 11/11 unit và widget tests tự động pass 100% (`offline_sync_queue_storage_test.dart`, `offline_sync_manager_test.dart`, `sync_status_bar_test.dart`).
    - Phân tích tĩnh `dart analyze lib test` đạt 0 issues trên toàn bộ dự án.


---

### BẢNG TIẾN ĐỘ CHUẨN HÓA SẢN PHẨM PRODUCTION (PRODUCTION HARDENING 2026)

| Đợt Triển Khai | Trọng Tâm Nghiệp Vụ & Kỹ Thuật | Trạng Thái | Số Lượng Test | Chất Lượng Code |
| :--- | :--- | :--- | :--- | :--- |
| **Đợt 1 (P0: Cốt lõi an toàn & Tính đúng đắn)** | • Luồng thanh toán theo căn hộ thực tế, loại bỏ fallback BIDV.<br>• Mặc định Fail-Closed, ném AppException khi lỗi, cấm mock ngầm.<br>• Gỡ .env khỏi asset bundle, xóa mật khẩu hardcode, xóa STK MB.<br>• Sửa logic quá hạn hóa đơn theo trọn vẹn ngày, hiển thị breakdown thật.<br>• Gỡ bỏ OCR giả lập, bắt buộc ảnh công tơ thật, chuẩn hóa triage từ khóa.<br>• Nối MFA TOTP trực tiếp vào sau đăng nhập màn hình Login. | **HOÀN THÀNH 100%** | 31/31 tests pass | 0 errors, 0 warnings |
| **Đợt 2 (P0/P1: Backend & RPC Security)** | • Định danh server-authoritative (`auth.uid()`), bỏ param client tự khai giả mạo.<br>• Bưu kiện: Hash SHA-256 mã PIN, ẩn plaintext với lễ tân, đối soát bảo mật qua RPC.<br>• Vé khách: Ký HMAC-SHA256 mã QR (`VisitorPassTokenService`), thời hạn và chống quét lặp.<br>• Biểu quyết & kiến nghị: Phân quyền theo Điều 102 Luật Nhà ở 2023 (chỉ `owner` biểu quyết chính thức).<br>• Sửa lỗi đọc key `apartment_id` và xóa bỏ triệt để fallback `'apt-01'`, `'usr-resident'`. | **HOÀN THÀNH 100%** | 16/16 tests pass | 0 errors, 0 warnings |
| **Đợt 3 (P1/P2: Trải nghiệm & Đồng bộ thông báo)** | • Khắc phục triệt để spam toast khi chuyển đổi căn hộ trong `ResidentHomeScreen`.<br>• Gom luồng thông báo duy nhất, chống lặp notification tray giữa màn hình và central service, loại bỏ heads-up cũ trước lúc mở app.<br>• Tích hợp `rootNavigatorKey` và deep-linking khi click thông báo (`getInitialMessage`, `onMessageOpenedApp`, `onSelectNotificationRoute`).<br>• Gỡ bỏ hoàn toàn chuỗi "Demo Payment" và "VietQR Mô Phỏng" trong booking, handbook, receipt.<br>• Cải tiến bộ Triage Engine chống false-positive từ vựng không dấu, bổ sung phím tắt gọi 114 (Cứu hỏa/Cứu nạn) & 115 (Cấp cứu) bên cạnh Hotline BQL. | **HOÀN THÀNH 100%** | 16/16 tests pass | 0 errors, 0 warnings |
| **Đợt 4 (Hoàn thiện UX Thương mại & Tối ưu Khung hình 60/120 FPS)** | • Lưu/chia sẻ ảnh PNG VietQR 1 chạm (`RepaintBoundary`), chạm `>= 48dp` + badge căn hộ trên màn hình phụ.<br>• Ghim `StickyEmergencyBar` và đưa thông báo lên ngay dưới Quick Actions trên Mobile; thanh chuyển tòa nhà `BuildingSwitcherDropdown` xuyên suốt 5 tab Desktop.<br>• Phím tắt `/`, `Ctrl+K`, `Esc` + ngăn chi tiết Slide-over trên Bàn Kế toán; check-in nhanh phím `Enter` tại Lễ tân.<br>• `LazyIndexedStack`, khử rebuild 30s (`listEquals`), tách `selectedInvoiceIdsProvider`, `.autoDispose`, `Future.wait`.<br>• Phân trang 25 dòng (`AppTablePaginationBar`) trên 6 `DataTable`, ảo hóa `SliverList.builder`, `O(N+M)` đánh giá KTV.<br>• Offload Excel/PDF/PDPL SHA-256 sang `runInBackground` + ghi file async; `cached_network_image` cacheKey ổn định có trần 200 mục + xóa cache khi logout + nén ảnh upload `1600px`. | **HOÀN THÀNH 100%** | 1,348 tests pass (3 skipped) | 0 errors, 0 warnings |
| **Đợt 5 (Cross-Review & Pre-Release Security/UX Hardening)** | • **Migration #54 (`20261201030000`) & 4 Edge Functions**: Vá schema drift & clean-DB replay, thêm `UNIQUE` trên `payment_transactions.idempotency_key` + `pg_advisory_xact_lock`, khóa `is_active`/`is_locked`/`is_aal2_if_mfa_enrolled()`, `role_delegations`, `SET search_path`, RBAC + atomic `pushed_at` claim trên `send-fcm-notification`, chuẩn hóa `+` VNPay & `503` transient errors trên `sepay-webhook`.<br>• **Flutter Data/Sync/Cache**: `Stream.multi` + `Expando` cho `rawInvoicesStream`, đồng bộ `buildingDashboardKpisProvider`, giữ giao dịch `UNMATCHED`, xóa disk cache khi logout + bọc `runZonedGuarded`, rollback Storage khi lỗi RPC, tách `dart:isolate`/`dart:io` tương thích Web.<br>• **UI/UX & Workstation**: Khử double top `SafeArea` + tương phản Dark Mode `StickyEmergencyBar`, sửa phím tắt `/` trong `AppSearchField`, `onSelectAll` chỉ chọn trang hiện tại, `RepaintBoundary` nền trắng cho QR, reset phân trang `_currentPage = 0` trên 6 bảng, sửa overflow & vùng chạm `>= 48dp`. | **HOÀN THÀNH 100%** | 1,358 tests pass (3 skipped) | 0 errors, 0 warnings |
| **Đợt 6 (Live DB/Storage Audit & Toàn Diện P0/P1/P2)** | • **Đợt 6A — Migration #55 (`20261205010000`) & FCM v4**: Sửa sai cột `role_delegations` (`delegate_id`, `is_revoked`, `ends_at`), mở RLS `payment_transactions_read` theo `building_id` cho giao dịch `UNMATCHED`, cô lập `reconcile_unmatched_payment_transaction`, đồng bộ `invoices.paid_amount`, cô lập `v_finance_buildings` trong `get_building_dashboard_kpis`, khóa private + MIME/size cho Storage buckets, rollback `pushed_at` trên `send-fcm-notification`.<br>• **Đợt 6B — 13 Lỗi P0 Client**: Sửa nút "Vào" lễ tân, `batch_record_meter_readings` ánh xạ `apartment_id`, `cancel_amenity_booking`, QR vé tiện ích UUID, cột `parking_slots`, `issue_ratings`, `resident_id` & UUID bàn giao, thông báo theo Block/Tầng, đồng bộ `activeBuildingIdProvider`, phục hồi `OfflineSyncManager.syncNow`, Router lễ tân/MFA gate, `ExcelExportHelper.shareFile`, và `risk_level` tuổi nợ.<br>• **Đợt 6C — P1/P2 Web, Auth/PDPL & UX**: Sửa drawer/dropdown/autofocus Bàn Kế toán, loại `cancelled` khỏi summary & xuất Excel đúng nhãn, bỏ `dart:io` ảnh ở 4 luồng upload tương thích Web, fail-closed `DataPrivacyService` & `PDPL` từ chối đăng xuất, bỏ đếm trùng rate limiter, khử double `SafeArea`, sửa `PhotoViewerScreen` & dọn `'N/A'`/`fontSize`. | **HOÀN THÀNH 100%** | 1,370+ tests pass (3 skipped) | 0 errors, 0 warnings |
