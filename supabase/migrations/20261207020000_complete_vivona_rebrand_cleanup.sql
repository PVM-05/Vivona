-- ==============================================================================
-- Migration #57: Complete Vivona Rebrand Cleanup (Live Data & RPC Settings)
-- Updates default seed organization/building names and replaces legacy
-- `pka.in_reschedule` GUC with `vivona.in_reschedule` in amenity RPCs/triggers.
-- Note: Preserves staff login emails (public.users.email) and active SePay
-- webhook secrets (public.building_payment_secrets.sepay_api_key).
-- ==============================================================================

-- 1. Cập nhật tổ chức mặc định nếu vẫn còn tên/slug PKA
UPDATE public.organizations
SET name = 'Tập đoàn Quản lý Vận hành Bất động sản Vivona Holdings',
    slug = 'vivona-holdings',
    updated_at = now()
WHERE id = '00000000-0000-0000-0000-000000000001'
  AND (name ILIKE '%PKA%' OR slug ILIKE '%pka%');

-- 2. Cập nhật tòa nhà mặc định nếu vẫn còn tên/mã PKA
UPDATE public.buildings
SET name = 'Chung cư Cao cấp Vivona Landmark Tower',
    code = 'VIV-01',
    bank_account_name = CASE
        WHEN bank_account_name ILIKE '%PKA%' THEN 'BQL TOA NHA VIVONA LANDMARK'
        ELSE bank_account_name
    END,
    updated_at = now()
WHERE id = '00000000-0000-0000-0000-000000000002'
  AND (name ILIKE '%PKA%' OR code ILIKE 'PKA%' OR bank_account_name ILIKE '%PKA%');

-- 3. Thay `pka.in_reschedule` -> `vivona.in_reschedule` trong trigger bảo vệ amenity_bookings
CREATE OR REPLACE FUNCTION public.check_amenity_booking_resident_update()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
  v_building_id UUID;
BEGIN
  IF current_setting('vivona.in_reschedule', true) = 'true'
     OR current_setting('vivona.in_waitlist_promotion', true) = 'true'
     OR pg_trigger_depth() > 1
     OR COALESCE(auth.jwt() ->> 'role', '') = 'service_role' THEN
    RETURN NEW;
  END IF;

  SELECT building_id INTO v_building_id
  FROM public.building_amenities
  WHERE id = NEW.amenity_id;

  IF v_building_id IS NULL OR NOT public.is_building_staff(
      v_building_id,
      ARRAY['admin', 'management', 'manager', 'owner', 'staff']
  ) THEN
    IF NOT (
      NEW.status = 'cancelled' OR
      (NEW.status = 'confirmed' AND OLD.status IN ('pending_payment', 'waitlist')) OR
      (NEW.status = 'pending_payment' AND OLD.status = 'waitlist')
    ) THEN
      RAISE EXCEPTION 'Cư dân chỉ được phép hủy lịch hoặc hoàn tất thanh toán đặt chỗ tiện ích';
    END IF;

    IF NEW.amenity_id IS DISTINCT FROM OLD.amenity_id OR
       NEW.booking_date IS DISTINCT FROM OLD.booking_date OR
       NEW.time_slot IS DISTINCT FROM OLD.time_slot OR
       NEW.fee_amount IS DISTINCT FROM OLD.fee_amount OR
       NEW.booked_by IS DISTINCT FROM OLD.booked_by OR
       NEW.apartment_id IS DISTINCT FROM OLD.apartment_id THEN
      RAISE EXCEPTION 'Không được phép thay đổi thông tin cốt lõi của lượt đặt chỗ';
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

-- 4. Thay `pka.in_reschedule` -> `vivona.in_reschedule` trong RPC đổi lịch tiện ích
CREATE OR REPLACE FUNCTION public.reschedule_amenity_booking(
    p_booking_id uuid,
    p_new_date date,
    p_new_time_slot character varying,
    p_new_guests_count integer DEFAULT NULL::integer,
    p_new_notes text DEFAULT NULL::text
)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_user_id UUID;
    v_booking RECORD;
    v_amenity RECORD;
    v_day_start TIMESTAMPTZ;
    v_day_end TIMESTAMPTZ;
    v_final_guests INT;
    v_current_slot_capacity INT;
    v_lock_id BIGINT;
    v_new_fee NUMERIC(12,2);
BEGIN
    v_user_id := auth.uid();
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Chưa đăng nhập vào hệ thống.' USING ERRCODE = '42501';
    END IF;

    SELECT * INTO v_booking
    FROM public.amenity_bookings
    WHERE id = p_booking_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Không tìm thấy lượt đặt tiện ích này.';
    END IF;

    SELECT * INTO v_amenity
    FROM public.building_amenities
    WHERE id = v_booking.amenity_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Không tìm thấy tiện ích tương ứng.';
    END IF;

    IF v_booking.booked_by <> v_user_id AND NOT (
        v_amenity.building_id IS NOT NULL
        AND public.is_building_staff(v_amenity.building_id, ARRAY['admin', 'management', 'manager', 'owner', 'staff'])
    ) THEN
        RAISE EXCEPTION 'Bạn không có quyền đổi lịch của người khác.' USING ERRCODE = '42501';
    END IF;

    IF v_booking.status = 'cancelled' THEN
        RAISE EXCEPTION 'Lịch đặt đã bị hủy, không thể đổi lịch.';
    END IF;

    IF v_booking.status = 'completed' THEN
        RAISE EXCEPTION 'Lịch đặt đã hoàn thành sử dụng, không thể đổi lịch.';
    END IF;

    IF p_new_date < CURRENT_DATE THEN
        RAISE EXCEPTION 'Không thể đổi lịch sang ngày trong quá khứ.';
    END IF;

    v_day_start := p_new_date::timestamp at time zone 'Asia/Ho_Chi_Minh';
    v_day_end := (p_new_date + 1)::timestamp at time zone 'Asia/Ho_Chi_Minh' - interval '1 second';

    IF EXISTS (
        SELECT 1 FROM public.amenity_maintenance_windows
        WHERE amenity_id = v_booking.amenity_id
          AND start_time <= v_day_end
          AND end_time >= v_day_start
    ) THEN
        RAISE EXCEPTION 'Tiện ích đang trong thời gian bảo trì vào ngày đã chọn.';
    END IF;

    v_lock_id := hashtext(v_booking.amenity_id::text || '_' || p_new_date::text || '_' || p_new_time_slot);
    PERFORM pg_advisory_xact_lock(v_lock_id);

    v_final_guests := COALESCE(p_new_guests_count, v_booking.guests_count, 1);
    IF v_final_guests < 1 THEN v_final_guests := 1; END IF;
    IF v_final_guests > v_amenity.max_capacity THEN
        RAISE EXCEPTION 'Số khách vượt quá sức chứa tối đa của tiện ích (% người)', v_amenity.max_capacity;
    END IF;

    IF v_amenity.booking_type = 'exclusive' THEN
        SELECT COUNT(*) INTO v_current_slot_capacity
        FROM public.amenity_bookings
        WHERE amenity_id = v_booking.amenity_id
          AND booking_date = p_new_date
          AND time_slot = p_new_time_slot
          AND status IN ('confirmed', 'pending_payment', 'completed')
          AND id <> p_booking_id;

        IF v_current_slot_capacity > 0 THEN
            RAISE EXCEPTION 'Khung giờ mới đã có người đặt trước (Độc quyền).';
        END IF;
    ELSE
        SELECT COALESCE(SUM(guests_count), 0) INTO v_current_slot_capacity
        FROM public.amenity_bookings
        WHERE amenity_id = v_booking.amenity_id
          AND booking_date = p_new_date
          AND time_slot = p_new_time_slot
          AND status IN ('confirmed', 'pending_payment', 'completed')
          AND id <> p_booking_id;

        IF (v_current_slot_capacity + v_final_guests) > v_amenity.max_capacity THEN
            RAISE EXCEPTION 'Khung giờ mới không đủ chỗ cho % khách (chỉ còn trống % chỗ).',
                v_final_guests, (v_amenity.max_capacity - v_current_slot_capacity);
        END IF;
    END IF;

    v_new_fee := CASE
        WHEN v_amenity.booking_type = 'shared' THEN COALESCE(v_amenity.fee_amount, 0) * v_final_guests
        ELSE COALESCE(v_amenity.fee_amount, 0)
    END;

    PERFORM set_config('vivona.in_reschedule', 'true', true);

    UPDATE public.amenity_bookings
    SET booking_date = p_new_date,
        time_slot = p_new_time_slot,
        guests_count = v_final_guests,
        fee_amount = v_new_fee,
        notes = COALESCE(p_new_notes, notes),
        updated_at = now()
    WHERE id = p_booking_id;

    PERFORM set_config('vivona.in_reschedule', 'false', true);

    UPDATE public.payment_transactions
    SET amount = (v_new_fee + COALESCE(v_booking.deposit_amount, 0)),
        updated_at = now()
    WHERE booking_id = p_booking_id
      AND status = 'PENDING';

    RETURN jsonb_build_object(
        'success', true,
        'message', 'Đổi lịch tiện ích thành công.',
        'booking_id', p_booking_id
    );
END;
$function$;
