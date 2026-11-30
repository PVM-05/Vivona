# Thiết kế RLS Policy (Row Level Security)

Để đảm bảo an toàn dữ liệu đa cơ sở (Multi-Tenant Isolation), **100% bảng nghiệp vụ** trong schema `public` đều bật RLS, kiểm soát truy cập thông qua `can_access_building`, `can_access_apartment`, `is_building_staff` (tích hợp cổng MFA AAL2 và ủy quyền `role_delegations`) và `is_super_admin`. Tuyệt đối không có policy `USING (true)` cho dữ liệu cư dân/tòa nhà.

## 1. Bảng `users`
- **SELECT**: Người dùng được phép đọc thông tin của chính mình (`id = auth.uid()`). Nhân sự tòa nhà (`is_building_staff`) chỉ đọc được hồ sơ cư dân/nhân sự thuộc tòa nhà mình quản lý; `is_super_admin()` (AAL2) xem được toàn bộ tổ chức.
- **INSERT**: Tạo qua Supabase Auth trigger hoặc quy trình kích hoạt cư dân hợp lệ.
- **DELETE**: Chỉ Super Admin / Ban quản lý được phân quyền theo phạm vi tòa nhà.
- **UPDATE**: 
  - Nhân sự quản trị được phân quyền cập nhật hồ sơ nhân sự/khóa tài khoản trong phạm vi tòa nhà; cư dân chỉ sửa `full_name`, `phone` của chính mình qua `update_own_profile`.
  - **Cơ chế phòng thủ 3 lớp (Defense-in-Depth) chống Leo thang đặc quyền (Privilege Escalation):**
    1. **Trigger cấp CSDL (`trg_prevent_role_self_escalation`)**: Chặn tự sửa `role` qua bất kỳ kênh REST/Client nào.
    2. **RLS WITH CHECK**: Từ chối UPDATE nếu payload thay đổi `role` trái phép.
    3. **RPC Function an toàn (`update_own_profile`)**: Chỉ nhận thông tin hồ sơ cơ bản, loại bỏ hoàn toàn tham số `role`.

## 2. Bảng `apartments`
- **SELECT**: Cư dân xem thông tin căn hộ thuộc về mình (`residents_apartments`); nhân sự tòa nhà xem căn hộ trong tòa nhà được giao (`can_access_building`). Người chưa đăng nhập (`anon`) bị từ chối tuyệt đối.
- **INSERT/UPDATE/DELETE**: Chỉ nhân sự Ban quản lý thuộc tòa nhà tương ứng (`is_building_staff`).

## 3. Bảng `residents_apartments`
- **SELECT**: Cư dân chỉ xem bản ghi `user_id = auth.uid()` (hoặc thành viên cùng căn hộ qua RPC `get_co_residents`). Nhân sự tòa nhà chỉ xem căn hộ thuộc tòa nhà mình phụ trách.
- **INSERT/UPDATE/DELETE**: Chỉ Ban quản lý tòa nhà được phân quyền mới được gắn hoặc kết thúc cư trú.

## 4. Bảng `invoices` và `invoice_items`
- **SELECT**: Cư dân chỉ đọc hóa đơn thuộc căn hộ mình (`can_access_apartment`); kế toán/BQL chỉ đọc hóa đơn của tòa nhà mình phụ trách.
- **UPDATE**: **Cấm tuyệt đối cư dân cập nhật `invoices.status`** qua REST API. Trạng thái `paid` chỉ được chuyển qua `process_sepay_webhook`, `vnpay-ipn` hoặc `record_manual_payment` (BQL/Kế toán).
- **INSERT/DELETE**: Chỉ Ban quản lý / Kế toán tòa nhà (`is_building_staff`).

## 5. Bảng `issue_reports`
- **SELECT**: Cư dân đọc phản ánh thuộc căn hộ mình (`can_access_apartment`). Nhân sự tòa nhà chỉ đọc phản ánh trong phạm vi tòa nhà mình quản lý.
- **INSERT**: Cư dân được phép tạo phản ánh mới (`reporter_id` bắt buộc phải là `auth.uid()`).
- **UPDATE**: Cư dân không được tự ý sửa nội dung phản ánh sau khi gửi. Ban quản lý được cập nhật `status` và `assigned_staff_id`.
- **DELETE**: Không ai được xóa (Soft delete hoặc giữ lại làm lịch sử).

## 6. Bảng `announcements`
- **SELECT**: Mọi tài khoản đã đăng nhập đều có quyền đọc.
- **INSERT/UPDATE/DELETE**: Chỉ Ban quản lý được quyền đăng hoặc chỉnh sửa thông báo.

## 7. Storage Bucket `issue-images`
- **INSERT (Upload)**: Mọi người dùng đã xác thực (`authenticated`) đều có thể tải ảnh lên đính kèm báo cáo sự cố (định dạng `/<uid>/...` hoặc `/<issue_report_id>/...`).
- **SELECT (Download)**: Giới hạn người dùng đã đăng nhập (`authenticated`), bao gồm cư dân trong tòa nhà và Ban quản lý/kỹ thuật viên xử lý sự cố.

## 8. Bảng `vehicles`
- **SELECT**: Cư dân chỉ xem phương tiện thuộc căn hộ của mình (`can_access_apartment`). Nhân sự tòa nhà xem danh sách xe trong phạm vi tòa nhà được giao.
- **INSERT**: Cư dân đăng ký xe vào căn hộ mình đang ở (trigger `check_vehicle_limits` kiểm soát giới hạn số lượng cho `motorbike`/`motorcycle`).
- **UPDATE**: Cư dân sửa/hủy xe `pending` qua RPC an toàn (`update_pending_vehicle`, `cancel_pending_vehicle`). Nhân sự tòa nhà duyệt hoặc từ chối kèm lý do.
- **DELETE**: Giới hạn theo nhân sự tòa nhà / chính chủ với xe chờ duyệt.

## 9. Bảng `payment_transactions` & `building_payment_secrets`
- **SELECT (`payment_transactions`)**: Cư dân xem lịch sử giao dịch thuộc căn hộ mình (`can_access_apartment`); BQL/Kế toán xem theo tòa nhà được phân công.
- **INSERT/UPDATE (`payment_transactions`)**: Thực hiện qua Webhook xác thực (`sepay-webhook`, `vnpay-ipn`) và RPC quản trị (`record_manual_payment`, `record_manual_amenity_payment`, `reconcile_unmatched_payment_transaction`). Cấm cư dân chèn/sửa trực tiếp qua REST API.
- **`building_payment_secrets`**: Lưu khóa `sepay_api_key` và `vnpay_hash_secret`; thu hồi hoàn toàn quyền truy cập của `anon` và `resident`, chỉ mở cho Admin/hàm `service_role`.

## 10. Bảng `building_amenities` & `amenity_bookings`
- **`building_amenities`**: Mọi người dùng `authenticated` đều có quyền xem danh sách tiện ích, biểu phí và khung giờ hoạt động (`SELECT`). Chỉ Ban quản lý có quyền thêm/sửa/xóa (`INSERT/UPDATE/DELETE`).
- **`amenity_bookings`**:
  - **SELECT**: Cư dân chỉ xem lịch sử đặt chỗ của chính mình hoặc của căn hộ mình. Ban quản lý xem toàn bộ lịch sử sử dụng tiện ích của tòa nhà.
  - **INSERT**: Cư dân đăng ký đặt chỗ qua RPC an toàn `book_amenity_slot` (kiểm tra trùng lịch, giới hạn sức chứa và khung bảo trì).
  - **UPDATE**: Cư dân chỉ được hủy lịch đặt (`status = 'cancelled'`) của chính mình trước giờ bắt đầu. Ban quản lý có quyền cập nhật trạng thái nhận/hoàn tiền cọc (`deposit_status`) hoặc check-in.

## 11. Bảng `user_fcm_tokens`
- **SELECT/INSERT/UPDATE**: Ràng buộc `user_id = auth.uid()`. Mỗi người dùng chỉ được quản lý token thiết bị của chính mình để nhận thông báo đẩy qua Firebase Cloud Messaging (FCM).

---

## Danh Sách Kịch Bản Kiểm Thử RLS (Test Cases)

| Mã Case | Mô tả kiểm thử | Kỳ vọng kết quả | Bằng chứng mã kiểm thử |
| :--- | :--- | :--- | :--- |
| **RLS-01** | Cư dân đọc danh sách hóa đơn | Chỉ trả về hóa đơn thuộc căn hộ của chính mình, không thấy hóa đơn căn khác | `test/integration/rls_security_test.dart` |
| **RLS-02** | Cư dân đọc chi tiết khoản phí (`invoice_items`) | Chỉ thấy các mục phí liên kết với hóa đơn căn hộ mình | `test/integration/rls_security_test.dart` |
| **RLS-03** | Cư dân cố tình đổi `invoices.status = 'paid'` qua REST API | Bị chặn, ném lỗi hoặc không cập nhật bản ghi | `test/integration/rls_security_test.dart` |
| **RLS-04** | Cư dân đọc phản ánh sự cố (`issue_reports`) | Chỉ thấy các phản ánh do mình tạo hoặc thuộc căn hộ mình | `test/integration/rls_security_test.dart` |
| **RLS-05** | **Cư dân cố tình nâng quyền `users.role = 'management'` qua REST API** | **Trigger & RLS chặn đứng, ném ngoại lệ, role không đổi** | `test/integration/rls_security_test.dart` |

