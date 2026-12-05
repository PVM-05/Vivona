-- ============================================================================
-- Migration 52: Phase 2 Scalability, Atomic Sequences, Indexes, InitPlan RLS & Set-Based RPCs
-- Date: 2026-12-01
-- Purpose:
--   1. Replace MAX(SUBSTRING(...))+1 / COUNT(*)+1 code generators with atomic PostgreSQL SEQUENCEs
--      and explicit `extensions.digest` / `extensions.gen_random_bytes` + `SET search_path`
--      across voucher/receipt/parcel/visitor/credit-note and activation functions.
--   2. Drop 17 duplicate/redundant non-constraint indexes; create 71 missing FK B-Tree indexes
--      plus hot expression/partial indexes (notifications announcement_id, idempotency_key, feeds).
--   3. Introduce InitPlan set-returning RLS helpers (`get_user_accessible_staff_buildings`,
--      `get_user_accessible_apartments`, `get_user_accessible_tenant_buildings`), fix 2 broken
--      multi-tenant policies (`buildings_manage_admin`, `organizations_manage_owner`), remove 18+
--      legacy duplicate `{public}` policies, and rewrite RLS policies with `(SELECT auth.uid())`.
--   4. Fix `42P01 relation "public.user_buildings" does not exist` in 3 bulk/dunning RPCs and
--      rewrite 6 batch/broadcast RPCs as set-based SQL operations.
--   5. Trim 8 non-streamed / write-heavy tables from `supabase_realtime` publication.
-- ============================================================================

BEGIN;

-- ============================================================================
-- PART 1: ATOMIC SEQUENCES, CONCURRENCY-SAFE CODE GENERATORS & SEARCH_PATH FIXES
-- ============================================================================

CREATE SEQUENCE IF NOT EXISTS public.apartment_ledger_entry_code_seq START WITH 1 INCREMENT BY 1;
CREATE SEQUENCE IF NOT EXISTS public.credit_note_code_seq START WITH 1 INCREMENT BY 1;
CREATE SEQUENCE IF NOT EXISTS public.parcel_code_seq START WITH 1 INCREMENT BY 1;
CREATE SEQUENCE IF NOT EXISTS public.visitor_pass_code_seq START WITH 1 INCREMENT BY 1;
CREATE SEQUENCE IF NOT EXISTS public.invoice_receipt_number_seq START WITH 1 INCREMENT BY 1;

GRANT USAGE, SELECT ON SEQUENCE public.apartment_ledger_entry_code_seq TO authenticated, service_role;
GRANT USAGE, SELECT ON SEQUENCE public.credit_note_code_seq TO authenticated, service_role;
GRANT USAGE, SELECT ON SEQUENCE public.parcel_code_seq TO authenticated, service_role;
GRANT USAGE, SELECT ON SEQUENCE public.visitor_pass_code_seq TO authenticated, service_role;
GRANT USAGE, SELECT ON SEQUENCE public.invoice_receipt_number_seq TO authenticated, service_role;

DO $$
DECLARE
    v_max BIGINT;
    v_curr BIGINT;
BEGIN
    SELECT COALESCE(MAX((regexp_match(entry_code, '([0-9]+)$'))[1]::BIGINT), 0)
    INTO v_max FROM public.apartment_ledger_entries;
    SELECT last_value INTO v_curr FROM public.apartment_ledger_entry_code_seq;
    IF v_max > 0 AND v_max >= v_curr THEN
        PERFORM setval('public.apartment_ledger_entry_code_seq', v_max, true);
    END IF;

    SELECT COALESCE(MAX((regexp_match(credit_note_code, '([0-9]+)$'))[1]::BIGINT), 0)
    INTO v_max FROM public.credit_notes;
    SELECT last_value INTO v_curr FROM public.credit_note_code_seq;
    IF v_max > 0 AND v_max >= v_curr THEN
        PERFORM setval('public.credit_note_code_seq', v_max, true);
    END IF;

    SELECT COALESCE(MAX((regexp_match(parcel_code, '([0-9]+)$'))[1]::BIGINT), 0)
    INTO v_max FROM public.parcels;
    SELECT last_value INTO v_curr FROM public.parcel_code_seq;
    IF v_max > 0 AND v_max >= v_curr THEN
        PERFORM setval('public.parcel_code_seq', v_max, true);
    END IF;

    SELECT COALESCE(MAX((regexp_match(pass_code, '([0-9]+)$'))[1]::BIGINT), 0)
    INTO v_max FROM public.visitor_access_passes;
    SELECT last_value INTO v_curr FROM public.visitor_pass_code_seq;
    IF v_max > 0 AND v_max >= v_curr THEN
        PERFORM setval('public.visitor_pass_code_seq', v_max, true);
    END IF;

    SELECT COALESCE(MAX((regexp_match(receipt_number, '([0-9]+)$'))[1]::BIGINT), 0)
    INTO v_max FROM public.invoices WHERE receipt_number IS NOT NULL;
    SELECT last_value INTO v_curr FROM public.invoice_receipt_number_seq;
    IF v_max > 0 AND v_max >= v_curr THEN
        PERFORM setval('public.invoice_receipt_number_seq', v_max, true);
    END IF;
END $$;

-- 1.1 record_apartment_ledger_entry (Atomic sequence instead of MAX+1)
CREATE OR REPLACE FUNCTION public.record_apartment_ledger_entry(
    p_building_id uuid,
    p_apartment_id uuid,
    p_entry_type character varying,
    p_amount numeric,
    p_period character varying,
    p_reference_type character varying,
    p_reference_id uuid DEFAULT NULL::uuid,
    p_description text DEFAULT ''::text,
    p_created_by uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_is_service BOOLEAN := COALESCE(auth.jwt() ->> 'role', '') = 'service_role';
    v_effective_creator UUID;
    v_apt_building_id UUID;
    v_current_balance NUMERIC(15,2) := 0.00;
    v_new_balance NUMERIC(15,2);
    v_entry_code TEXT;
    v_seq BIGINT;
    v_seq_str TEXT;
    v_entry_id UUID;
BEGIN
    SELECT building_id INTO v_apt_building_id
    FROM public.apartments
    WHERE id = p_apartment_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Không tìm thấy căn hộ mục tiêu.' USING ERRCODE = '22023';
    END IF;

    IF v_apt_building_id IS DISTINCT FROM p_building_id THEN
        RAISE EXCEPTION 'Căn hộ không thuộc tòa nhà được chỉ định.' USING ERRCODE = '22023';
    END IF;

    IF NOT (
        v_is_service
        OR pg_trigger_depth() > 0
        OR public.is_building_staff(
            p_building_id,
            ARRAY['admin', 'management', 'manager', 'owner', 'accountant']
        )
    ) THEN
        RAISE EXCEPTION 'Truy cập bị từ chối: Chỉ Ban Quản Lý hoặc Kế toán tòa nhà mới có quyền ghi bút toán sổ cái.'
            USING ERRCODE = '42501';
    END IF;

    IF p_amount <= 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'Số tiền bút toán phải lớn hơn 0');
    END IF;

    v_effective_creator := CASE
        WHEN v_is_service OR pg_trigger_depth() > 0 THEN COALESCE(p_created_by, auth.uid())
        ELSE auth.uid()
    END;

    SELECT balance_after INTO v_current_balance
    FROM public.apartment_ledger_entries
    WHERE apartment_id = p_apartment_id
    ORDER BY created_at DESC, id DESC
    LIMIT 1;

    IF v_current_balance IS NULL THEN
        v_current_balance := 0.00;
    END IF;

    IF p_entry_type IN ('DEBIT', 'DEBIT_NOTE', 'REFUND') THEN
        v_new_balance := v_current_balance + p_amount;
    ELSIF p_entry_type IN ('CREDIT', 'CREDIT_NOTE') THEN
        v_new_balance := v_current_balance - p_amount;
    ELSE
        RETURN jsonb_build_object('success', false, 'error', 'Loại bút toán không hợp lệ: ' || p_entry_type);
    END IF;

    v_seq := nextval('public.apartment_ledger_entry_code_seq');
    v_seq_str := CASE WHEN v_seq < 100000 THEN LPAD(v_seq::TEXT, 5, '0') ELSE v_seq::TEXT END;
    v_entry_code := 'LE-' || REPLACE(COALESCE(p_period, to_char(now(), 'YYYYMM')), '-', '') || '-' || v_seq_str;

    INSERT INTO public.apartment_ledger_entries (
        building_id,
        apartment_id,
        entry_code,
        entry_type,
        amount,
        balance_after,
        period,
        reference_type,
        reference_id,
        description,
        created_by,
        created_at
    ) VALUES (
        p_building_id,
        p_apartment_id,
        v_entry_code,
        p_entry_type,
        p_amount,
        v_new_balance,
        p_period,
        p_reference_type,
        p_reference_id,
        p_description,
        v_effective_creator,
        now()
    )
    RETURNING id INTO v_entry_id;

    RETURN jsonb_build_object(
        'success', true,
        'entry_id', v_entry_id,
        'entry_code', v_entry_code,
        'balance_after', v_new_balance
    );
END;
$function$;

-- 1.2 issue_credit_note (Atomic sequence instead of MAX+1)
CREATE OR REPLACE FUNCTION public.issue_credit_note(
    p_building_id uuid,
    p_apartment_id uuid,
    p_invoice_id uuid DEFAULT NULL::uuid,
    p_note_type character varying DEFAULT 'CREDIT'::character varying,
    p_amount numeric DEFAULT 0.00,
    p_reason text DEFAULT ''::text,
    p_approved_by uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_is_service BOOLEAN := COALESCE(auth.jwt() ->> 'role', '') = 'service_role';
    v_effective_approver UUID;
    v_apt_building_id UUID;
    v_credit_note_id UUID;
    v_credit_note_code TEXT;
    v_seq BIGINT;
    v_seq_str TEXT;
    v_period TEXT;
    v_ledger_result JSONB;
    v_entry_type TEXT;
BEGIN
    SELECT building_id INTO v_apt_building_id
    FROM public.apartments
    WHERE id = p_apartment_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Không tìm thấy căn hộ mục tiêu.' USING ERRCODE = '22023';
    END IF;

    IF v_apt_building_id IS DISTINCT FROM p_building_id THEN
        RAISE EXCEPTION 'Căn hộ không thuộc tòa nhà được chỉ định.' USING ERRCODE = '22023';
    END IF;

    IF NOT (
        v_is_service
        OR public.is_building_staff(
            p_building_id,
            ARRAY['admin', 'management', 'manager', 'owner', 'accountant']
        )
    ) THEN
        RAISE EXCEPTION 'Truy cập bị từ chối: Chỉ Ban Quản Lý hoặc Kế toán tòa nhà mới có quyền phát hành phiếu điều chỉnh công nợ.'
            USING ERRCODE = '42501';
    END IF;

    IF p_amount <= 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'Số tiền điều chỉnh phải lớn hơn 0');
    END IF;

    v_effective_approver := CASE
        WHEN v_is_service THEN COALESCE(p_approved_by, auth.uid())
        ELSE auth.uid()
    END;

    v_period := TO_CHAR(now(), 'YYYY-MM');
    v_seq := nextval('public.credit_note_code_seq');
    v_seq_str := CASE WHEN v_seq < 100000 THEN LPAD(v_seq::TEXT, 5, '0') ELSE v_seq::TEXT END;
    v_credit_note_code := 'CN-' || REPLACE(v_period, '-', '') || '-' || v_seq_str;

    INSERT INTO public.credit_notes (
        credit_note_code,
        building_id,
        apartment_id,
        invoice_id,
        note_type,
        amount,
        reason,
        status,
        approved_by,
        approved_at,
        created_at
    ) VALUES (
        v_credit_note_code,
        p_building_id,
        p_apartment_id,
        p_invoice_id,
        p_note_type,
        p_amount,
        p_reason,
        'APPROVED',
        v_effective_approver,
        now(),
        now()
    )
    RETURNING id INTO v_credit_note_id;

    IF p_note_type = 'CREDIT' THEN
        v_entry_type := 'CREDIT_NOTE';
    ELSE
        v_entry_type := 'DEBIT_NOTE';
    END IF;

    v_ledger_result := public.record_apartment_ledger_entry(
        p_building_id := p_building_id,
        p_apartment_id := p_apartment_id,
        p_entry_type := v_entry_type,
        p_amount := p_amount,
        p_period := v_period,
        p_reference_type := 'CREDIT_NOTE',
        p_reference_id := v_credit_note_id,
        p_description := 'Phiếu điều chỉnh ' || v_credit_note_code || ': ' || COALESCE(p_reason, ''),
        p_created_by := v_effective_approver
    );

    RETURN jsonb_build_object(
        'success', true,
        'credit_note_id', v_credit_note_id,
        'credit_note_code', v_credit_note_code,
        'balance_after', v_ledger_result->>'balance_after'
    );
END;
$function$;

-- 1.3 fn_generate_parcel_code_and_pin (Atomic sequence + SET search_path + extensions.digest)
CREATE OR REPLACE FUNCTION public.fn_generate_parcel_code_and_pin()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'extensions', 'pg_catalog'
AS $function$
DECLARE
    v_prefix TEXT;
    v_seq_num BIGINT;
    v_seq_str TEXT;
    v_random_pin TEXT;
BEGIN
    IF NEW.parcel_code IS NULL OR NEW.parcel_code = '' THEN
        v_prefix := 'PCL-' || to_char(COALESCE(NEW.arrived_at, now()), 'YYYYMM') || '-';
        v_seq_num := nextval('public.parcel_code_seq');
        v_seq_str := CASE WHEN v_seq_num < 100000 THEN LPAD(v_seq_num::TEXT, 5, '0') ELSE v_seq_num::TEXT END;
        NEW.parcel_code := v_prefix || v_seq_str;
    END IF;

    IF NEW.pickup_pin IS NULL OR NEW.pickup_pin = '' THEN
        v_random_pin := floor(100000 + random() * 900000)::TEXT;
        NEW.pickup_pin := v_random_pin;
    END IF;

    NEW.pickup_pin_hash := encode(extensions.digest(TRIM(NEW.pickup_pin), 'sha256'), 'hex');
    NEW.updated_at := timezone('utc'::text, now());
    RETURN NEW;
END;
$function$;

-- 1.4 fn_generate_visitor_pass_code (Atomic sequence)
CREATE OR REPLACE FUNCTION public.fn_generate_visitor_pass_code()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_prefix TEXT;
    v_seq_num BIGINT;
    v_seq_str TEXT;
BEGIN
    IF NEW.pass_code IS NULL OR NEW.pass_code = '' THEN
        v_prefix := 'VP-' || to_char(COALESCE(NEW.created_at, now()), 'YYYYMM') || '-';
        v_seq_num := nextval('public.visitor_pass_code_seq');
        v_seq_str := CASE WHEN v_seq_num < 100000 THEN LPAD(v_seq_num::TEXT, 5, '0') ELSE v_seq_num::TEXT END;
        NEW.pass_code := v_prefix || v_seq_str;
    END IF;

    IF NEW.qr_payload IS NULL OR NEW.qr_payload = '' THEN
        NEW.qr_payload := 'VIVONAPASS:' || NEW.pass_code || ':' || SUBSTRING(gen_random_uuid()::TEXT FROM 1 FOR 8);
    END IF;

    NEW.updated_at := timezone('utc'::text, now());
    RETURN NEW;
END;
$function$;

-- 1.5 generate_receipt_number (Atomic sequence instead of COUNT(*)+1)
CREATE OR REPLACE FUNCTION public.generate_receipt_number(p_invoice_id uuid)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_is_service BOOLEAN := COALESCE(auth.jwt() ->> 'role', '') = 'service_role';
    v_inv RECORD;
    v_building_id UUID;
    v_is_staff BOOLEAN := FALSE;
    v_seq BIGINT;
    v_seq_str TEXT;
    v_period TEXT;
    v_receipt_number TEXT;
    v_lookup_code TEXT;
BEGIN
    SELECT i.*, a.building_id INTO v_inv
    FROM public.invoices i
    JOIN public.apartments a ON a.id = i.apartment_id
    WHERE i.id = p_invoice_id
    FOR UPDATE OF i;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Không tìm thấy hóa đơn yêu cầu cấp số biên lai.' USING ERRCODE = '22023';
    END IF;

    v_building_id := v_inv.building_id;
    v_is_staff := public.is_building_staff(
        v_building_id,
        ARRAY['admin', 'management', 'manager', 'owner', 'accountant']
    );

    IF NOT (
        v_is_service
        OR v_is_staff
        OR (v_inv.status = 'paid' AND public.can_access_apartment(v_inv.apartment_id))
    ) THEN
        RAISE EXCEPTION 'Truy cập bị từ chối: Bạn không có quyền cấp hoặc xem số biên lai cho hóa đơn này.'
            USING ERRCODE = '42501';
    END IF;

    IF v_inv.receipt_number IS NOT NULL THEN
        RETURN v_inv.receipt_number;
    END IF;

    SELECT to_char(CURRENT_DATE, 'YYYYMM') INTO v_period;
    v_seq := nextval('public.invoice_receipt_number_seq');
    v_seq_str := CASE WHEN v_seq < 100000 THEN LPAD(v_seq::TEXT, 5, '0') ELSE v_seq::TEXT END;
    v_receipt_number := 'PT-' || v_period || '-' || v_seq_str;
    v_lookup_code := UPPER(SUBSTRING(MD5(p_invoice_id::text || clock_timestamp()::text) FROM 1 FOR 8));

    UPDATE public.invoices
    SET receipt_number = v_receipt_number,
        einvoice_lookup_code = COALESCE(einvoice_lookup_code, v_lookup_code),
        paid_amount = CASE
            WHEN v_inv.status = 'paid' OR v_is_service OR v_is_staff
                THEN COALESCE(paid_amount, v_inv.total_amount, 0)
            ELSE paid_amount
        END
    WHERE id = p_invoice_id AND receipt_number IS NULL;

    RETURN v_receipt_number;
END;
$function$;

-- 1.6 Explicit extensions.digest / extensions.gen_random_bytes in 6 parcel & activation functions
CREATE OR REPLACE FUNCTION public.collect_parcel(
    p_parcel_id uuid,
    p_pickup_pin text,
    p_staff_id uuid DEFAULT NULL::uuid,
    p_collected_by text DEFAULT 'Cư dân'::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_catalog'
AS $function$
DECLARE
    v_parcel public.parcels%ROWTYPE;
    v_building_id UUID;
    v_staff_id UUID := auth.uid();
    v_input_hash TEXT;
BEGIN
    IF v_staff_id IS NULL THEN
        RAISE EXCEPTION 'Yêu cầu đăng nhập nhân sự lễ tân.' USING ERRCODE = '42501';
    END IF;

    SELECT * INTO v_parcel FROM public.parcels WHERE id = p_parcel_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'message', 'Không tìm thấy kiện hàng yêu cầu.');
    END IF;

    SELECT building_id INTO v_building_id FROM public.apartments WHERE id = v_parcel.apartment_id;
    IF NOT public.is_building_staff(v_building_id) THEN
        RAISE EXCEPTION 'Truy cập bị từ chối: Chỉ nhân sự tòa nhà mới có quyền xác nhận bàn giao bưu kiện.' USING ERRCODE = '42501';
    END IF;

    IF v_parcel.status = 'collected' THEN
        RETURN jsonb_build_object('success', false, 'message', 'Kiện hàng này đã được bàn giao trước đó.');
    END IF;

    v_input_hash := encode(extensions.digest(TRIM(COALESCE(p_pickup_pin, '')), 'sha256'), 'hex');
    IF v_parcel.pickup_pin_hash IS NOT NULL AND v_parcel.pickup_pin_hash != '' THEN
        IF v_input_hash != v_parcel.pickup_pin_hash THEN
            RETURN jsonb_build_object('success', false, 'message', 'Mã PIN nhận hàng không chính xác!');
        END IF;
    ELSIF TRIM(COALESCE(p_pickup_pin, '')) != v_parcel.pickup_pin THEN
        RETURN jsonb_build_object('success', false, 'message', 'Mã PIN nhận hàng không chính xác!');
    END IF;

    UPDATE public.parcels
    SET status = 'collected', collected_at = now(), handover_staff_id = v_staff_id,
        collected_by = COALESCE(p_collected_by, 'Cư dân'), updated_at = now()
    WHERE id = v_parcel.id;

    RETURN jsonb_build_object(
        'success', true,
        'message', 'Bàn giao bưu kiện thành công.',
        'parcel_code', v_parcel.parcel_code,
        'tracking_number', v_parcel.tracking_number
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.complete_resident_activation(
    p_phone text,
    p_activation_code text,
    p_otp_code text,
    p_auth_user_id uuid,
    p_email text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_catalog'
AS $function$
DECLARE
    v_norm_phone TEXT;
    v_norm_code TEXT;
    v_norm_otp TEXT;
    v_code_hash TEXT;
    v_act RECORD;
    v_old_user RECORD;
    v_apt_code TEXT;
    v_effective_auth_id UUID;
BEGIN
    v_norm_phone := REGEXP_REPLACE(TRIM(COALESCE(p_phone, '')), '[^0-9]', '', 'g');
    v_norm_code := UPPER(TRIM(COALESCE(p_activation_code, '')));
    v_norm_otp := TRIM(COALESCE(p_otp_code, ''));
    v_code_hash := encode(extensions.digest(v_norm_code, 'sha256'), 'hex');

    IF COALESCE(auth.jwt() ->> 'role', '') = 'service_role' THEN
        v_effective_auth_id := p_auth_user_id;
    ELSE
        IF auth.uid() IS NULL THEN
            RETURN jsonb_build_object('success', FALSE, 'message', 'Phiên xác thực chưa được thiết lập. Vui lòng thử lại.');
        END IF;
        IF p_auth_user_id IS NOT NULL AND p_auth_user_id != auth.uid() THEN
            RAISE EXCEPTION 'Truy cập bị từ chối: Mã định danh tài khoản không khớp phiên đăng nhập.' USING ERRCODE = '42501';
        END IF;
        v_effective_auth_id := auth.uid();
    END IF;

    IF v_effective_auth_id IS NULL THEN
        RETURN jsonb_build_object('success', FALSE, 'message', 'Thiếu thông tin nhận diện tài khoản xác thực.');
    END IF;

    SELECT * INTO v_act
    FROM public.resident_activations
    WHERE phone = v_norm_phone
      AND status = 'otp_sent'
      AND (
          (activation_code_hash IS NOT NULL AND activation_code_hash = v_code_hash)
          OR (activation_code_hash IS NULL AND UPPER(activation_code) = v_norm_code)
      )
    ORDER BY created_at DESC
    LIMIT 1
    FOR UPDATE;

    IF v_act IS NULL THEN
        RETURN jsonb_build_object('success', FALSE, 'message', 'Phiên kích hoạt không hợp lệ hoặc đã hết hạn.');
    END IF;

    IF COALESCE(v_act.otp_attempts, 0) >= 5 THEN
        UPDATE public.resident_activations SET status = 'locked', updated_at = CURRENT_TIMESTAMP WHERE id = v_act.id;
        RETURN jsonb_build_object('success', FALSE, 'message', 'Mã OTP đã bị khóa do nhập sai quá 5 lần.');
    END IF;

    IF v_act.otp_expires_at IS NOT NULL AND v_act.otp_expires_at < CURRENT_TIMESTAMP THEN
        RETURN jsonb_build_object('success', FALSE, 'message', 'Mã xác thực OTP đã hết hạn.');
    END IF;

    IF v_act.otp_code IS DISTINCT FROM v_norm_otp THEN
        UPDATE public.resident_activations
        SET otp_attempts = COALESCE(otp_attempts, 0) + 1, updated_at = CURRENT_TIMESTAMP
        WHERE id = v_act.id;
        RETURN jsonb_build_object('success', FALSE, 'message', 'Mã xác thực OTP không chính xác.');
    END IF;

    SELECT * INTO v_old_user FROM public.users WHERE id = v_act.user_id;
    SELECT code INTO v_apt_code FROM public.apartments WHERE id = v_act.apartment_id;

    IF v_effective_auth_id != v_act.user_id THEN
        INSERT INTO public.users (id, full_name, phone, role, email, is_active, created_at, updated_at)
        VALUES (
            v_effective_auth_id,
            COALESCE(v_old_user.full_name, 'Cư dân'),
            v_norm_phone,
            'resident',
            COALESCE(p_email, v_old_user.email, v_norm_phone || '@vivona.vn'),
            TRUE,
            COALESCE(v_old_user.created_at, CURRENT_TIMESTAMP),
            CURRENT_TIMESTAMP
        )
        ON CONFLICT (id) DO UPDATE SET
            full_name = EXCLUDED.full_name,
            phone = EXCLUDED.phone,
            email = EXCLUDED.email,
            is_active = TRUE,
            updated_at = CURRENT_TIMESTAMP;

        UPDATE public.residents_apartments
        SET user_id = v_effective_auth_id, updated_at = CURRENT_TIMESTAMP
        WHERE user_id = v_act.user_id;

        UPDATE public.apartments SET is_empty = FALSE, updated_at = CURRENT_TIMESTAMP WHERE id = v_act.apartment_id;
        DELETE FROM public.users WHERE id = v_act.user_id AND role = 'resident' AND COALESCE(is_active, FALSE) = FALSE;
    ELSE
        UPDATE public.users
        SET is_active = TRUE,
            email = COALESCE(p_email, email, v_norm_phone || '@vivona.vn'),
            updated_at = CURRENT_TIMESTAMP
        WHERE id = v_effective_auth_id;

        UPDATE public.apartments SET is_empty = FALSE, updated_at = CURRENT_TIMESTAMP WHERE id = v_act.apartment_id;
    END IF;

    UPDATE public.resident_activations
    SET status = 'activated', user_id = v_effective_auth_id, otp_attempts = 0, updated_at = CURRENT_TIMESTAMP
    WHERE id = v_act.id;

    RETURN jsonb_build_object(
        'success', TRUE,
        'message', 'Kích hoạt tài khoản thành công! Chào mừng bạn đến với Vivona.',
        'apartment_code', v_apt_code,
        'user_id', v_effective_auth_id
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.generate_resident_activation_codes(p_building_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_catalog'
AS $function$
DECLARE
    v_calling_user_id UUID := auth.uid();
    v_is_service BOOLEAN := (COALESCE(auth.jwt() ->> 'role', '') = 'service_role');
    v_count INT := 0;
    v_record RECORD;
    v_code TEXT;
    v_code_hash TEXT;
BEGIN
    IF NOT v_is_service THEN
        IF p_building_id IS NOT NULL THEN
            IF NOT public.is_building_staff(p_building_id, ARRAY['admin', 'management', 'manager', 'owner', 'staff', 'receptionist']) THEN
                RAISE EXCEPTION 'Truy cập bị từ chối: Bạn không có quyền tạo mã kích hoạt cho tòa nhà này.' USING ERRCODE = '42501';
            END IF;
        ELSIF NOT public.is_super_admin() THEN
            RAISE EXCEPTION 'Truy cập bị từ chối: Vui lòng chỉ định tòa nhà hợp lệ.' USING ERRCODE = '42501';
        END IF;
    END IF;

    FOR v_record IN
        SELECT ra.user_id, ra.apartment_id, u.phone
        FROM public.residents_apartments ra
        JOIN public.users u ON u.id = ra.user_id
        JOIN public.apartments a ON a.id = ra.apartment_id
        WHERE (p_building_id IS NULL OR a.building_id = p_building_id)
          AND (v_is_service OR a.building_id IN (SELECT public.get_user_accessible_buildings(v_calling_user_id)))
          AND COALESCE(u.is_active, FALSE) = FALSE
          AND NOT EXISTS (
              SELECT 1 FROM public.resident_activations act
              WHERE act.user_id = ra.user_id AND act.status IN ('pending', 'otp_sent', 'activated')
          )
    LOOP
        v_code := UPPER(SUBSTRING(encode(extensions.gen_random_bytes(6), 'hex') FROM 1 FOR 8));
        v_code_hash := encode(extensions.digest(v_code, 'sha256'), 'hex');

        INSERT INTO public.resident_activations (
            user_id, apartment_id, phone, activation_code, activation_code_hash,
            status, expires_at, created_at, updated_at
        ) VALUES (
            v_record.user_id, v_record.apartment_id, v_record.phone, v_code, v_code_hash,
            'pending', CURRENT_TIMESTAMP + INTERVAL '30 days', CURRENT_TIMESTAMP, CURRENT_TIMESTAMP
        );
        v_count := v_count + 1;
    END LOOP;

    RETURN jsonb_build_object(
        'success', TRUE,
        'generated_count', v_count,
        'message', 'Đã sinh thành công ' || v_count || ' mã kích hoạt cho cư dân.'
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.regenerate_resident_activation(p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_catalog'
AS $function$
DECLARE
    v_is_service BOOLEAN := COALESCE(auth.jwt() ->> 'role', '') = 'service_role';
    v_caller_id UUID := auth.uid();
    v_user RECORD;
    v_apartment_id UUID;
    v_apt_code VARCHAR;
    v_building_id UUID;
    v_code VARCHAR(32);
    v_hash VARCHAR(64);
BEGIN
    SELECT * INTO v_user FROM public.users WHERE id = p_user_id;
    IF v_user IS NULL THEN
        RETURN jsonb_build_object('success', FALSE, 'message', 'Không tìm thấy hồ sơ cư dân.');
    END IF;

    SELECT ra.apartment_id, a.code, a.building_id
    INTO v_apartment_id, v_apt_code, v_building_id
    FROM public.residents_apartments ra
    JOIN public.apartments a ON a.id = ra.apartment_id
    WHERE ra.user_id = p_user_id AND COALESCE(ra.status, 'active') = 'active'
    LIMIT 1;

    IF v_apartment_id IS NULL THEN
        RETURN jsonb_build_object('success', FALSE, 'message', 'Cư dân chưa được gắn vào bất kỳ căn hộ nào.');
    END IF;

    IF NOT (
        v_is_service
        OR public.is_building_staff(
            v_building_id,
            ARRAY['admin', 'management', 'manager', 'owner', 'staff', 'receptionist']
        )
    ) THEN
        RAISE EXCEPTION 'Truy cập bị từ chối: Chỉ Ban Quản Lý tòa nhà này mới có quyền cấp lại mã kích hoạt.'
            USING ERRCODE = '42501';
    END IF;

    IF v_user.is_active = TRUE THEN
        RETURN jsonb_build_object('success', FALSE, 'message', 'Cư dân này đã kích hoạt tài khoản thành công, không thể cấp lại mã.');
    END IF;

    UPDATE public.resident_activations
    SET status = 'revoked', updated_at = CURRENT_TIMESTAMP
    WHERE user_id = p_user_id AND status IN ('pending', 'otp_sent');

    v_code := 'ACT-' || LPAD((FLOOR(RANDOM() * 900000) + 100000)::TEXT, 6, '0');
    v_hash := encode(extensions.digest(v_code, 'sha256'), 'hex');

    INSERT INTO public.resident_activations (
        user_id,
        apartment_id,
        phone,
        activation_code,
        activation_code_hash,
        code_attempts,
        invited_by,
        status,
        expires_at
    ) VALUES (
        p_user_id,
        v_apartment_id,
        v_user.phone,
        v_code,
        v_hash,
        0,
        v_caller_id,
        'pending',
        CURRENT_TIMESTAMP + INTERVAL '30 days'
    );

    RETURN jsonb_build_object(
        'success', TRUE,
        'message', 'Đã cấp lại mã kích hoạt thành công.',
        'activation_code', v_code,
        'phone', v_user.phone,
        'apartment_code', v_apt_code
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.verify_activation_code(p_phone text, p_activation_code text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_catalog'
AS $function$
DECLARE
    v_clean_phone TEXT;
    v_clean_code TEXT;
    v_record RECORD;
    v_user_name TEXT;
    v_apartment_code TEXT;
    v_otp_code TEXT;
    v_hashed_input TEXT;
    v_is_prod BOOLEAN;
BEGIN
    v_clean_phone := regexp_replace(p_phone, '[^0-9]', '', 'g');
    v_clean_code := UPPER(TRIM(p_activation_code));
    v_is_prod := public.is_production_environment();

    SELECT * INTO v_record
    FROM public.resident_activations
    WHERE phone = v_clean_phone AND status IN ('pending', 'otp_sent')
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'success', FALSE,
            'error_code', 'NOT_FOUND',
            'message', 'Không tìm thấy thông tin kích hoạt cho số điện thoại này. Vui lòng liên hệ BQL.'
        );
    END IF;

    IF COALESCE(v_record.code_attempts, 0) >= 5 THEN
        RETURN jsonb_build_object(
            'success', FALSE,
            'error_code', 'MAX_ATTEMPTS_EXCEEDED',
            'message', 'Mã kích hoạt đã bị khóa do nhập sai quá 5 lần. Vui lòng yêu cầu BQL cấp mã mới.'
        );
    END IF;

    IF COALESCE(v_record.expires_at, v_record.created_at + INTERVAL '30 days') < CURRENT_TIMESTAMP THEN
        RETURN jsonb_build_object(
            'success', FALSE,
            'error_code', 'EXPIRED',
            'message', 'Mã kích hoạt đã hết hạn. Vui lòng liên hệ Ban Quản Lý để được cấp mã mới.'
        );
    END IF;

    v_hashed_input := encode(extensions.digest(v_clean_code, 'sha256'), 'hex');
    IF v_record.activation_code_hash IS NOT NULL AND v_record.activation_code_hash != '' THEN
        IF v_record.activation_code_hash != v_hashed_input THEN
            UPDATE public.resident_activations
            SET code_attempts = COALESCE(code_attempts, 0) + 1, updated_at = CURRENT_TIMESTAMP
            WHERE id = v_record.id;
            RETURN jsonb_build_object(
                'success', FALSE,
                'error_code', 'INVALID_CODE',
                'message', 'Mã kích hoạt không chính xác. Bạn còn ' || (4 - COALESCE(v_record.code_attempts, 0)) || ' lần thử.'
            );
        END IF;
    ELSE
        IF UPPER(TRIM(v_record.activation_code)) != v_clean_code THEN
            UPDATE public.resident_activations
            SET code_attempts = COALESCE(code_attempts, 0) + 1, updated_at = CURRENT_TIMESTAMP
            WHERE id = v_record.id;
            RETURN jsonb_build_object(
                'success', FALSE,
                'error_code', 'INVALID_CODE',
                'message', 'Mã kích hoạt không chính xác. Bạn còn ' || (4 - COALESCE(v_record.code_attempts, 0)) || ' lần thử.'
            );
        END IF;
    END IF;

    v_otp_code := lpad(floor(random() * 900000 + 100000)::text, 6, '0');

    UPDATE public.resident_activations
    SET status = 'otp_sent',
        otp_code = v_otp_code,
        otp_expires_at = CURRENT_TIMESTAMP + INTERVAL '10 minutes',
        code_attempts = 0,
        updated_at = CURRENT_TIMESTAMP
    WHERE id = v_record.id;

    SELECT full_name INTO v_user_name FROM public.users WHERE id = v_record.user_id;
    SELECT code INTO v_apartment_code FROM public.apartments WHERE id = v_record.apartment_id;

    IF NOT v_is_prod THEN
        RETURN jsonb_build_object(
            'success', TRUE,
            'user_name', COALESCE(v_user_name, 'Cư dân'),
            'full_name', COALESCE(v_user_name, 'Cư dân'),
            'apartment_code', COALESCE(v_apartment_code, ''),
            'phone', v_clean_phone,
            'activation_code', v_clean_code,
            'otp_hint', v_otp_code,
            'is_production', FALSE,
            'message', 'Mã kích hoạt hợp lệ. Chế độ thử nghiệm: Mã OTP tự động điền là ' || v_otp_code
        );
    ELSE
        RETURN jsonb_build_object(
            'success', TRUE,
            'user_name', COALESCE(v_user_name, 'Cư dân'),
            'full_name', COALESCE(v_user_name, 'Cư dân'),
            'apartment_code', COALESCE(v_apartment_code, ''),
            'phone', v_clean_phone,
            'activation_code', v_clean_code,
            'is_production', TRUE,
            'sms_dispatched', FALSE,
            'message', 'Mã kích hoạt hợp lệ. Lưu ý: Cổng SMS Brandname của tòa nhà chưa được kết nối. Vui lòng liên hệ trực tiếp Ban Quản Lý tòa nhà để nhận mã xác thực OTP.'
        );
    END IF;
END;
$function$;

CREATE OR REPLACE FUNCTION public.verify_activation_otp(p_phone text, p_activation_code text, p_otp_code text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_catalog'
AS $function$
DECLARE
    v_norm_phone TEXT;
    v_norm_code TEXT;
    v_norm_otp TEXT;
    v_code_hash TEXT;
    v_act RECORD;
BEGIN
    v_norm_phone := REGEXP_REPLACE(TRIM(COALESCE(p_phone, '')), '[^0-9]', '', 'g');
    v_norm_code := UPPER(TRIM(COALESCE(p_activation_code, '')));
    v_norm_otp := TRIM(COALESCE(p_otp_code, ''));
    v_code_hash := encode(extensions.digest(v_norm_code, 'sha256'), 'hex');

    SELECT * INTO v_act
    FROM public.resident_activations
    WHERE phone = v_norm_phone
      AND status = 'otp_sent'
      AND (
          (activation_code_hash IS NOT NULL AND activation_code_hash = v_code_hash)
          OR (activation_code_hash IS NULL AND UPPER(activation_code) = v_norm_code)
      )
    ORDER BY created_at DESC
    LIMIT 1
    FOR UPDATE;

    IF v_act IS NULL THEN
        RETURN jsonb_build_object('success', FALSE, 'message', 'Phiên xác thực không hợp lệ hoặc đã hết hạn.');
    END IF;

    IF COALESCE(v_act.otp_attempts, 0) >= 5 THEN
        UPDATE public.resident_activations SET status = 'locked', updated_at = CURRENT_TIMESTAMP WHERE id = v_act.id;
        RETURN jsonb_build_object('success', FALSE, 'message', 'Mã OTP đã bị khóa do nhập sai quá 5 lần. Vui lòng liên hệ BQL.');
    END IF;

    IF v_act.otp_expires_at IS NOT NULL AND v_act.otp_expires_at < CURRENT_TIMESTAMP THEN
        RETURN jsonb_build_object('success', FALSE, 'message', 'Mã xác thực OTP đã hết hạn. Vui lòng yêu cầu gửi lại mã mới.');
    END IF;

    IF v_act.otp_code IS DISTINCT FROM v_norm_otp THEN
        UPDATE public.resident_activations
        SET otp_attempts = COALESCE(otp_attempts, 0) + 1, updated_at = CURRENT_TIMESTAMP
        WHERE id = v_act.id;
        RETURN jsonb_build_object('success', FALSE, 'message', 'Mã xác thực OTP không chính xác.');
    END IF;

    RETURN jsonb_build_object('success', TRUE, 'message', 'Xác thực OTP thành công. Vui lòng thiết lập mật khẩu đăng nhập mới.');
END;
$function$;

-- 1.7 Trigger search_path & sequence LPAD safety + 8-hex invoice payment_code collision reduction
CREATE OR REPLACE FUNCTION public.fn_generate_handover_report_code()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_year_month VARCHAR(6);
    v_seq_num BIGINT;
    v_seq_str TEXT;
BEGIN
    IF NEW.report_code IS NULL OR NEW.report_code = '' THEN
        v_year_month := to_char(CURRENT_DATE, 'YYYYMM');
        v_seq_num := nextval('public.handover_report_code_seq');
        v_seq_str := CASE WHEN v_seq_num < 100000 THEN LPAD(v_seq_num::TEXT, 5, '0') ELSE v_seq_num::TEXT END;
        NEW.report_code := 'HO-' || v_year_month || '-' || v_seq_str;
    END IF;

    IF NEW.lookup_code IS NULL OR NEW.lookup_code = '' THEN
        NEW.lookup_code := 'HK-' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 10));
    END IF;

    IF NEW.handover_type = 'move_out' THEN
        NEW.deposit_refund := GREATEST(0, NEW.deposit_held - NEW.total_deduction);
    END IF;

    RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.generate_petition_code()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_prefix TEXT;
    v_seq_num BIGINT;
    v_seq_str TEXT;
BEGIN
    IF NEW.petition_code IS NULL OR NEW.petition_code = '' THEN
        v_prefix := 'PET-' || to_char(NOW(), 'YYYYMM') || '-';
        v_seq_num := nextval('public.petition_code_seq');
        v_seq_str := CASE WHEN v_seq_num < 100000 THEN LPAD(v_seq_num::TEXT, 5, '0') ELSE v_seq_num::TEXT END;
        NEW.petition_code := v_prefix || v_seq_str;
    END IF;
    RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.generate_poll_code()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_prefix TEXT;
    v_seq_num BIGINT;
    v_seq_str TEXT;
BEGIN
    IF NEW.poll_code IS NULL OR NEW.poll_code = '' THEN
        v_prefix := 'POLL-' || to_char(NOW(), 'YYYYMM') || '-';
        v_seq_num := nextval('public.poll_code_seq');
        v_seq_str := CASE WHEN v_seq_num < 100000 THEN LPAD(v_seq_num::TEXT, 5, '0') ELSE v_seq_num::TEXT END;
        NEW.poll_code := v_prefix || v_seq_str;
    END IF;
    RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.fn_generate_invoice_payment_code()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_period_digits TEXT;
BEGIN
    IF NEW.payment_code IS NULL OR NEW.payment_code = '' THEN
        v_period_digits := regexp_replace(COALESCE(substring(NEW.period from 3), to_char(CURRENT_DATE, 'YYMM')), '[^0-9]', '', 'g');
        IF length(v_period_digits) < 4 THEN
            v_period_digits := to_char(CURRENT_DATE, 'YYMM');
        ELSE
            v_period_digits := substring(v_period_digits, 1, 4);
        END IF;
        NEW.payment_code := 'INV' || v_period_digits || upper(substring(replace(NEW.id::text, '-', ''), 1, 8));
    END IF;
    RETURN NEW;
END;
$function$;


-- ============================================================================
-- PART 2: DROP 17 DUPLICATE INDEXES & CREATE 71 FK + STRATEGIC INDEXES
-- ============================================================================

DROP INDEX IF EXISTS public.idx_ap_building_period;
DROP INDEX IF EXISTS public.idx_amenity_bookings_date;
DROP INDEX IF EXISTS public.idx_handovers_code;
DROP INDEX IF EXISTS public.idx_apt_invites_code;
DROP INDEX IF EXISTS public.idx_ale_entry_code;
DROP INDEX IF EXISTS public.idx_cn_code;
DROP INDEX IF EXISTS public.idx_invoices_apt_period;
DROP INDEX IF EXISTS public.idx_invoices_lookup_code;
DROP INDEX IF EXISTS public.idx_notifications_user_read;
DROP INDEX IF EXISTS public.idx_org_mem_org;
DROP INDEX IF EXISTS public.idx_endorsements_petition_id;
DROP INDEX IF EXISTS public.idx_poll_votes_poll_id;
DROP INDEX IF EXISTS public.idx_residents_apartments_apt;
DROP INDEX IF EXISTS public.idx_residents_apartments_user;
DROP INDEX IF EXISTS public.idx_user_fcm_tokens_user;
DROP INDEX IF EXISTS public.idx_vehicles_apartment;
DROP INDEX IF EXISTS public.idx_vehicles_apartment_id;

-- Hot expression, partial & covering indexes (also covering 17 hot FK columns)
CREATE INDEX IF NOT EXISTS idx_notifications_announcement_id_read
    ON public.notifications ((payload->>'announcement_id'), is_read);
CREATE INDEX IF NOT EXISTS idx_notifications_user_read_created
    ON public.notifications (user_id, is_read, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_notifications_apartment_created
    ON public.notifications (apartment_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_payment_transactions_idempotency_key
    ON public.payment_transactions (idempotency_key)
    WHERE idempotency_key IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_payment_transactions_apartment_created
    ON public.payment_transactions (apartment_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_payment_transactions_invoice_status
    ON public.payment_transactions (invoice_id, status);
CREATE INDEX IF NOT EXISTS idx_payment_transactions_booking
    ON public.payment_transactions (booking_id);
CREATE INDEX IF NOT EXISTS idx_payment_transactions_user_created
    ON public.payment_transactions (user_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_announcements_building_feed
    ON public.announcements (building_id, is_pinned DESC, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_building_amenities_building_active
    ON public.building_amenities (building_id, is_active);
CREATE INDEX IF NOT EXISTS idx_building_equipments_building_maint
    ON public.building_equipments (building_id, next_maintenance_date);
CREATE INDEX IF NOT EXISTS idx_building_rules_building_active
    ON public.building_rules (building_id, is_active);
CREATE INDEX IF NOT EXISTS idx_credit_notes_building_created
    ON public.credit_notes (building_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_link_requests_apartment_status
    ON public.apartment_link_requests (apartment_id, status);
CREATE INDEX IF NOT EXISTS idx_link_requests_user_created
    ON public.apartment_link_requests (user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_issue_reports_assigned_status
    ON public.issue_reports (assigned_staff_id, status);
CREATE INDEX IF NOT EXISTS idx_issue_reports_reporter_created
    ON public.issue_reports (reporter_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_petitions_building_status_created
    ON public.resident_petitions (building_id, status, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_visitor_tickets_building_status_created
    ON public.visitor_parking_tickets (building_id, status, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_invoices_status_due_date
    ON public.invoices (status, due_date);

-- Clean-DB replay safeguard for columns existing on live DB before Migration #52
ALTER TABLE public.equipment_maintenance_tasks
    ADD COLUMN IF NOT EXISTS technician_id UUID REFERENCES public.users(id) ON DELETE SET NULL;
ALTER TABLE public.vehicles
    ADD COLUMN IF NOT EXISTS registered_by UUID REFERENCES public.users(id) ON DELETE SET NULL;

-- Remaining 54 FK leading B-Tree indexes (achieving 0 unindexed single-column FKs in public)
CREATE INDEX IF NOT EXISTS idx_accounting_periods_closed_by ON public.accounting_periods (closed_by);
CREATE INDEX IF NOT EXISTS idx_amenity_bookings_booked_by ON public.amenity_bookings (booked_by);
CREATE INDEX IF NOT EXISTS idx_amenity_bookings_checked_in_by ON public.amenity_bookings (checked_in_by);
CREATE INDEX IF NOT EXISTS idx_amenity_bookings_inspected_by ON public.amenity_bookings (inspected_by);
CREATE INDEX IF NOT EXISTS idx_amenity_maint_windows_created_by ON public.amenity_maintenance_windows (created_by);
CREATE INDEX IF NOT EXISTS idx_apartment_handovers_conducted_by ON public.apartment_handovers (conducted_by);
CREATE INDEX IF NOT EXISTS idx_apartment_handovers_contract_id ON public.apartment_handovers (contract_id);
CREATE INDEX IF NOT EXISTS idx_apartment_invitations_created_by ON public.apartment_invitations (created_by);
CREATE INDEX IF NOT EXISTS idx_ale_created_by ON public.apartment_ledger_entries (created_by);
CREATE INDEX IF NOT EXISTS idx_building_memberships_apartment_id ON public.building_memberships (apartment_id);
CREATE INDEX IF NOT EXISTS idx_building_staff_building_id ON public.building_staff (building_id);
CREATE INDEX IF NOT EXISTS idx_buildings_organization_id ON public.buildings (organization_id);
CREATE INDEX IF NOT EXISTS idx_credit_notes_approved_by ON public.credit_notes (approved_by);
CREATE INDEX IF NOT EXISTS idx_dunning_actions_performed_by ON public.dunning_actions (performed_by);
CREATE INDEX IF NOT EXISTS idx_emergency_contacts_building_id ON public.emergency_contacts (building_id);
CREATE INDEX IF NOT EXISTS idx_equip_maint_tasks_created_by ON public.equipment_maintenance_tasks (created_by);
CREATE INDEX IF NOT EXISTS idx_equip_maint_tasks_equipment_id ON public.equipment_maintenance_tasks (equipment_id);
CREATE INDEX IF NOT EXISTS idx_equip_maint_tasks_technician_id ON public.equipment_maintenance_tasks (technician_id);
CREATE INDEX IF NOT EXISTS idx_fee_schedules_building_id ON public.fee_schedules (building_id);
CREATE INDEX IF NOT EXISTS idx_handover_items_asset_id ON public.handover_items (asset_id);
CREATE INDEX IF NOT EXISTS idx_issue_comments_user_id ON public.issue_comments (user_id);
CREATE INDEX IF NOT EXISTS idx_issue_images_issue_report_id ON public.issue_images (issue_report_id);
CREATE INDEX IF NOT EXISTS idx_issue_materials_issue_report_id ON public.issue_materials (issue_report_id);
CREATE INDEX IF NOT EXISTS idx_issue_materials_material_id ON public.issue_materials (material_id);
CREATE INDEX IF NOT EXISTS idx_issue_ratings_reporter_id ON public.issue_ratings (reporter_id);
CREATE INDEX IF NOT EXISTS idx_issue_ratings_user_id ON public.issue_ratings (user_id);
CREATE INDEX IF NOT EXISTS idx_mft_created_by ON public.maintenance_fund_transactions (created_by);
CREATE INDEX IF NOT EXISTS idx_mft_fund_id ON public.maintenance_fund_transactions (fund_id);
CREATE INDEX IF NOT EXISTS idx_maintenance_funds_building_id ON public.maintenance_funds (building_id);
CREATE INDEX IF NOT EXISTS idx_meter_submissions_reader_id ON public.meter_reading_submissions (reader_id);
CREATE INDEX IF NOT EXISTS idx_meter_submissions_reviewed_by ON public.meter_reading_submissions (reviewed_by);
CREATE INDEX IF NOT EXISTS idx_meter_submissions_submitted_by ON public.meter_reading_submissions (submitted_by);
CREATE INDEX IF NOT EXISTS idx_org_subscriptions_plan_id ON public.organization_subscriptions (plan_id);
CREATE INDEX IF NOT EXISTS idx_parcels_handover_staff_id ON public.parcels (handover_staff_id);
CREATE INDEX IF NOT EXISTS idx_parcels_received_staff_id ON public.parcels (received_staff_id);
CREATE INDEX IF NOT EXISTS idx_parking_slots_assigned_apartment_id ON public.parking_slots (assigned_apartment_id);
CREATE INDEX IF NOT EXISTS idx_parking_slots_assigned_vehicle_id ON public.parking_slots (assigned_vehicle_id);
CREATE INDEX IF NOT EXISTS idx_payment_transactions_confirmed_by ON public.payment_transactions (confirmed_by);
CREATE INDEX IF NOT EXISTS idx_petition_endorsements_apartment_id ON public.petition_endorsements (apartment_id);
CREATE INDEX IF NOT EXISTS idx_petition_endorsements_user_id ON public.petition_endorsements (user_id);
CREATE INDEX IF NOT EXISTS idx_poll_votes_voter_user_id ON public.poll_votes (voter_user_id);
CREATE INDEX IF NOT EXISTS idx_polls_created_by ON public.polls (created_by);
CREATE INDEX IF NOT EXISTS idx_resident_activations_invited_by ON public.resident_activations (invited_by);
CREATE INDEX IF NOT EXISTS idx_resident_activations_revoked_by ON public.resident_activations (revoked_by);
CREATE INDEX IF NOT EXISTS idx_resident_activations_user_id ON public.resident_activations (user_id);
CREATE INDEX IF NOT EXISTS idx_resident_petitions_author_user_id ON public.resident_petitions (author_user_id);
CREATE INDEX IF NOT EXISTS idx_resident_petitions_responded_by_staff_id ON public.resident_petitions (responded_by_staff_id);
CREATE INDEX IF NOT EXISTS idx_role_change_log_changed_by ON public.role_change_log (changed_by);
CREATE INDEX IF NOT EXISTS idx_role_change_log_target_user_id ON public.role_change_log (target_user_id);
CREATE INDEX IF NOT EXISTS idx_vehicles_approved_by ON public.vehicles (approved_by);
CREATE INDEX IF NOT EXISTS idx_vehicles_registered_by ON public.vehicles (registered_by);
CREATE INDEX IF NOT EXISTS idx_vehicles_user_id ON public.vehicles (user_id);
CREATE INDEX IF NOT EXISTS idx_visitor_passes_check_in_guard_id ON public.visitor_access_passes (check_in_guard_id);
CREATE INDEX IF NOT EXISTS idx_visitor_passes_check_out_guard_id ON public.visitor_access_passes (check_out_guard_id);
CREATE INDEX IF NOT EXISTS idx_visitor_passes_host_user_id ON public.visitor_access_passes (host_user_id);


-- ============================================================================
-- PART 3: SET-RETURNING RLS HELPERS (INITPLAN), FIX BROKEN ORG POLICIES & REWRITE RLS
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_user_accessible_staff_buildings(
    p_required_roles text[] DEFAULT ARRAY[
        'admin'::text, 'management'::text, 'manager'::text, 'owner'::text,
        'staff'::text, 'accountant'::text, 'technician'::text,
        'security'::text, 'receptionist'::text
    ]
)
RETURNS SETOF uuid
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_uid UUID := auth.uid();
    v_user_role TEXT;
    v_has_global_delegation BOOLEAN := FALSE;
BEGIN
    IF v_uid IS NULL THEN
        RETURN;
    END IF;

    IF NOT public.is_aal2_if_mfa_enrolled() THEN
        RETURN;
    END IF;

    SELECT role::TEXT INTO v_user_role
    FROM public.users
    WHERE id = v_uid
      AND is_active = true
      AND is_locked = false;

    IF v_user_role IS NULL THEN
        RETURN;
    END IF;

    IF v_user_role = 'admin' THEN
        RETURN QUERY SELECT id FROM public.buildings;
        RETURN;
    END IF;

    SELECT EXISTS (
        SELECT 1 FROM public.role_delegations rd
        WHERE rd.delegate_id = v_uid
          AND rd.is_revoked = false
          AND rd.starts_at <= now()
          AND rd.ends_at >= now()
          AND rd.delegated_role::TEXT = ANY(p_required_roles)
          AND rd.building_id IS NULL
    ) INTO v_has_global_delegation;

    RETURN QUERY
    SELECT DISTINCT bm.building_id
    FROM public.building_memberships bm
    WHERE bm.user_id = v_uid
      AND bm.is_active = true
      AND (bm.expires_at IS NULL OR bm.expires_at > now())
      AND (bm.building_role = ANY(p_required_roles) OR 'all' = ANY(p_required_roles))

    UNION

    SELECT DISTINCT b.id
    FROM public.buildings b
    JOIN public.organization_memberships om ON om.organization_id = b.organization_id
    WHERE om.user_id = v_uid
      AND om.is_active = true
      AND om.org_role IN ('owner', 'admin')

    UNION

    SELECT DISTINCT rd.building_id
    FROM public.role_delegations rd
    WHERE rd.delegate_id = v_uid
      AND rd.is_revoked = false
      AND rd.starts_at <= now()
      AND rd.ends_at >= now()
      AND rd.delegated_role::TEXT = ANY(p_required_roles)
      AND rd.building_id IS NOT NULL

    UNION

    SELECT DISTINCT b_acc
    FROM public.get_user_accessible_buildings(v_uid) AS b_acc
    WHERE v_user_role = ANY(p_required_roles)
       OR v_has_global_delegation;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_user_accessible_apartments()
RETURNS SETOF uuid
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_uid UUID := auth.uid();
BEGIN
    IF v_uid IS NULL THEN
        RETURN;
    END IF;

    IF public.is_super_admin() THEN
        RETURN QUERY SELECT id FROM public.apartments;
        RETURN;
    END IF;

    RETURN QUERY
    SELECT ra.apartment_id
    FROM public.residents_apartments ra
    WHERE ra.user_id = v_uid
      AND COALESCE(ra.status, 'active') = 'active'

    UNION

    SELECT a.id
    FROM public.apartments a
    WHERE a.building_id IN (SELECT public.get_user_accessible_staff_buildings());
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_user_accessible_tenant_buildings()
RETURNS SETOF uuid
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_uid UUID := auth.uid();
BEGIN
    IF v_uid IS NULL THEN
        RETURN;
    END IF;

    IF public.is_super_admin() THEN
        RETURN QUERY SELECT id FROM public.buildings;
        RETURN;
    END IF;

    RETURN QUERY
    SELECT public.get_user_accessible_buildings(v_uid)

    UNION

    SELECT DISTINCT a.building_id
    FROM public.residents_apartments ra
    JOIN public.apartments a ON a.id = ra.apartment_id
    WHERE ra.user_id = v_uid
      AND COALESCE(ra.status, 'active') = 'active'
      AND a.building_id IS NOT NULL;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_user_accessible_staff_buildings(text[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_user_accessible_staff_buildings(text[]) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_user_accessible_apartments() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_user_accessible_apartments() TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_user_accessible_tenant_buildings() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_user_accessible_tenant_buildings() TO authenticated, service_role;

-- 3.1 Drop redundant legacy / `{public}` policies
DROP POLICY IF EXISTS "Resident xem apartments của mình" ON public.apartments;
DROP POLICY IF EXISTS "Resident xem hóa đơn của căn hộ mình" ON public.invoices;
DROP POLICY IF EXISTS "Resident xem invoices của mình" ON public.invoices;
DROP POLICY IF EXISTS "Resident xem chi tiết hóa đơn căn hộ mình" ON public.invoice_items;
DROP POLICY IF EXISTS "Resident xem invoice_items của mình" ON public.invoice_items;
DROP POLICY IF EXISTS "Resident xem liên kết của mình" ON public.residents_apartments;
DROP POLICY IF EXISTS "Resident tạo yêu cầu" ON public.apartment_link_requests;
DROP POLICY IF EXISTS "Resident xem yêu cầu của mình" ON public.apartment_link_requests;
DROP POLICY IF EXISTS "Resident xóa yêu cầu bị từ chối hoặc đã hủy c" ON public.apartment_link_requests;
DROP POLICY IF EXISTS "link_requests_delete_admin" ON public.apartment_link_requests;
DROP POLICY IF EXISTS "Resident sửa issue_reports khi pending" ON public.issue_reports;
DROP POLICY IF EXISTS "Resident tạo issue_reports" ON public.issue_reports;
DROP POLICY IF EXISTS "Resident xem issue_reports của mình" ON public.issue_reports;
DROP POLICY IF EXISTS "Resident xóa issue_reports khi pending" ON public.issue_reports;
DROP POLICY IF EXISTS "Resident thêm issue_images khi pending" ON public.issue_images;
DROP POLICY IF EXISTS "Resident tạo issue_images" ON public.issue_images;
DROP POLICY IF EXISTS "Resident xóa issue_images khi pending" ON public.issue_images;
DROP POLICY IF EXISTS "issue_images_delete_admin" ON public.issue_images;
DROP POLICY IF EXISTS "Chỉ Admin mới xem được role_change_log" ON public.role_change_log;
DROP POLICY IF EXISTS "Delegate xem ủy quyền của mình" ON public.role_delegations;
DROP POLICY IF EXISTS "Users can delete own FCM tokens" ON public.user_fcm_tokens;
DROP POLICY IF EXISTS "Users can insert own FCM tokens" ON public.user_fcm_tokens;
DROP POLICY IF EXISTS "Users can update own FCM tokens" ON public.user_fcm_tokens;
DROP POLICY IF EXISTS "Users xem dữ liệu của chính mình" ON public.users;
DROP POLICY IF EXISTS "vehicles_insert_resident" ON public.vehicles;
DROP POLICY IF EXISTS "visitor_tickets_read" ON public.visitor_parking_tickets;

-- 3.2 Fix broken organization/building policies + convert all policies to InitPlan `(SELECT ...)`

-- accounting_periods
DROP POLICY IF EXISTS "ap_manage_policy" ON public.accounting_periods;
CREATE POLICY "ap_manage_policy" ON public.accounting_periods
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
    );

DROP POLICY IF EXISTS "ap_read_policy" ON public.accounting_periods;
CREATE POLICY "ap_read_policy" ON public.accounting_periods
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_tenant_buildings())
    );

-- amenity_bookings
DROP POLICY IF EXISTS "amenity_bookings_insert_resident" ON public.amenity_bookings;
CREATE POLICY "amenity_bookings_insert_resident" ON public.amenity_bookings
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (booked_by = (SELECT auth.uid()));

DROP POLICY IF EXISTS "amenity_bookings_read" ON public.amenity_bookings;
CREATE POLICY "amenity_bookings_read" ON public.amenity_bookings
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (booked_by = (SELECT auth.uid()))
        OR (SELECT public.is_super_admin())
        OR apartment_id IN (SELECT public.get_user_accessible_apartments())
    );

DROP POLICY IF EXISTS "amenity_bookings_update" ON public.amenity_bookings;
CREATE POLICY "amenity_bookings_update" ON public.amenity_bookings
    AS PERMISSIVE FOR UPDATE TO authenticated
    USING (
        (booked_by = (SELECT auth.uid()))
        OR (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = amenity_bookings.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
    )
    WITH CHECK (
        (booked_by = (SELECT auth.uid()))
        OR (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = amenity_bookings.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
    );

DROP POLICY IF EXISTS "amenity_bookings_delete_admin" ON public.amenity_bookings;
CREATE POLICY "amenity_bookings_delete_admin" ON public.amenity_bookings
    AS PERMISSIVE FOR DELETE TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = amenity_bookings.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
    );

-- amenity_maintenance_windows
DROP POLICY IF EXISTS "maintenance_windows_manage_tenant" ON public.amenity_maintenance_windows;
CREATE POLICY "maintenance_windows_manage_tenant" ON public.amenity_maintenance_windows
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.building_amenities ba
            WHERE ba.id = amenity_maintenance_windows.amenity_id
              AND ba.building_id IS NOT NULL
              AND ba.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.building_amenities ba
            WHERE ba.id = amenity_maintenance_windows.amenity_id
              AND ba.building_id IS NOT NULL
              AND ba.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician']))
        )
    );

DROP POLICY IF EXISTS "maintenance_windows_read" ON public.amenity_maintenance_windows;
CREATE POLICY "maintenance_windows_read" ON public.amenity_maintenance_windows
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.building_amenities ba
            WHERE ba.id = amenity_maintenance_windows.amenity_id
              AND (ba.building_id IS NULL OR ba.building_id IN (SELECT public.get_user_accessible_tenant_buildings()))
        )
    );

-- announcements
DROP POLICY IF EXISTS "announcements_write_admin" ON public.announcements;
CREATE POLICY "announcements_write_admin" ON public.announcements
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'receptionist']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'receptionist']))
        )
    );

DROP POLICY IF EXISTS "announcements_read_tenant" ON public.announcements;
CREATE POLICY "announcements_read_tenant" ON public.announcements
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        building_id IS NULL
        OR (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_tenant_buildings())
    );

-- apartment_assets
DROP POLICY IF EXISTS "assets_modify_policy" ON public.apartment_assets;
CREATE POLICY "assets_modify_policy" ON public.apartment_assets
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = apartment_assets.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = apartment_assets.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician']))
        )
    );

DROP POLICY IF EXISTS "assets_select_policy" ON public.apartment_assets;
CREATE POLICY "assets_select_policy" ON public.apartment_assets
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR apartment_id IN (SELECT public.get_user_accessible_apartments())
    );

-- apartment_handovers
DROP POLICY IF EXISTS "handovers_insert_policy" ON public.apartment_handovers;
CREATE POLICY "handovers_insert_policy" ON public.apartment_handovers
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician']))
    );

DROP POLICY IF EXISTS "handovers_select_policy" ON public.apartment_handovers;
CREATE POLICY "handovers_select_policy" ON public.apartment_handovers
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (conducted_by = (SELECT auth.uid()))
        OR (resident_id = (SELECT auth.uid()))
        OR (SELECT public.is_super_admin())
        OR apartment_id IN (SELECT public.get_user_accessible_apartments())
    );

DROP POLICY IF EXISTS "handovers_update_policy" ON public.apartment_handovers;
CREATE POLICY "handovers_update_policy" ON public.apartment_handovers
    AS PERMISSIVE FOR UPDATE TO authenticated
    USING (
        (resident_id = (SELECT auth.uid()))
        OR (conducted_by = (SELECT auth.uid()))
        OR (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician']))
    )
    WITH CHECK (
        (resident_id = (SELECT auth.uid()))
        OR (conducted_by = (SELECT auth.uid()))
        OR (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician']))
    );

-- apartment_invitations
DROP POLICY IF EXISTS "invitations_insert_policy" ON public.apartment_invitations;
CREATE POLICY "invitations_insert_policy" ON public.apartment_invitations
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        created_by = (SELECT auth.uid())
        AND (
            (SELECT public.is_super_admin())
            OR EXISTS (
                SELECT 1 FROM public.apartments a
                WHERE a.id = apartment_invitations.apartment_id
                  AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'receptionist']))
            )
            OR EXISTS (
                SELECT 1 FROM public.residents_apartments ra
                WHERE ra.apartment_id = apartment_invitations.apartment_id
                  AND ra.user_id = (SELECT auth.uid())
                  AND ra.relation_role = 'owner'::public.relation_type
                  AND COALESCE(ra.status, 'active') = 'active'
            )
        )
    );

DROP POLICY IF EXISTS "invitations_select_policy" ON public.apartment_invitations;
CREATE POLICY "invitations_select_policy" ON public.apartment_invitations
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = apartment_invitations.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'receptionist']))
        )
        OR EXISTS (
            SELECT 1 FROM public.residents_apartments ra
            WHERE ra.apartment_id = apartment_invitations.apartment_id
              AND ra.user_id = (SELECT auth.uid())
              AND ra.relation_role = 'owner'::public.relation_type
              AND COALESCE(ra.status, 'active') = 'active'
        )
    );

DROP POLICY IF EXISTS "invitations_update_policy" ON public.apartment_invitations;
CREATE POLICY "invitations_update_policy" ON public.apartment_invitations
    AS PERMISSIVE FOR UPDATE TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = apartment_invitations.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'receptionist']))
        )
        OR EXISTS (
            SELECT 1 FROM public.residents_apartments ra
            WHERE ra.apartment_id = apartment_invitations.apartment_id
              AND ra.user_id = (SELECT auth.uid())
              AND ra.relation_role = 'owner'::public.relation_type
              AND COALESCE(ra.status, 'active') = 'active'
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = apartment_invitations.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'receptionist']))
        )
        OR EXISTS (
            SELECT 1 FROM public.residents_apartments ra
            WHERE ra.apartment_id = apartment_invitations.apartment_id
              AND ra.user_id = (SELECT auth.uid())
              AND ra.relation_role = 'owner'::public.relation_type
              AND COALESCE(ra.status, 'active') = 'active'
        )
    );

-- apartment_ledger_entries
DROP POLICY IF EXISTS "ale_insert_policy" ON public.apartment_ledger_entries;
CREATE POLICY "ale_insert_policy" ON public.apartment_ledger_entries
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
    );

DROP POLICY IF EXISTS "ale_read_policy" ON public.apartment_ledger_entries;
CREATE POLICY "ale_read_policy" ON public.apartment_ledger_entries
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
        OR EXISTS (
            SELECT 1 FROM public.residents_apartments ra
            WHERE ra.user_id = (SELECT auth.uid())
              AND ra.apartment_id = apartment_ledger_entries.apartment_id
              AND COALESCE(ra.status, 'active') = 'active'
        )
    );

-- apartment_link_requests
DROP POLICY IF EXISTS "link_requests_insert_resident" ON public.apartment_link_requests;
CREATE POLICY "link_requests_insert_resident" ON public.apartment_link_requests
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (user_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "link_requests_read" ON public.apartment_link_requests;
CREATE POLICY "link_requests_read" ON public.apartment_link_requests
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (user_id = (SELECT auth.uid()))
        OR (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = apartment_link_requests.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'receptionist']))
        )
    );

DROP POLICY IF EXISTS "link_requests_update_admin" ON public.apartment_link_requests;
CREATE POLICY "link_requests_update_admin" ON public.apartment_link_requests
    AS PERMISSIVE FOR UPDATE TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = apartment_link_requests.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'receptionist']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = apartment_link_requests.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'receptionist']))
        )
    );

DROP POLICY IF EXISTS "link_requests_delete" ON public.apartment_link_requests;
CREATE POLICY "link_requests_delete" ON public.apartment_link_requests
    AS PERMISSIVE FOR DELETE TO authenticated
    USING (
        ((user_id = (SELECT auth.uid())) AND status::text IN ('rejected', 'cancelled'))
        OR (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = apartment_link_requests.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'receptionist']))
        )
    );

-- apartments
DROP POLICY IF EXISTS "apartments_write_admin" ON public.apartments;
CREATE POLICY "apartments_write_admin" ON public.apartments
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
    );

DROP POLICY IF EXISTS "apartments_read_tenant" ON public.apartments;
CREATE POLICY "apartments_read_tenant" ON public.apartments
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_tenant_buildings())
    );

-- audit_logs
DROP POLICY IF EXISTS "audit_logs_insert" ON public.audit_logs;
CREATE POLICY "audit_logs_insert" ON public.audit_logs
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        actor_id = (SELECT auth.uid())
        AND (
            action::text IN (
                'PDPL_DATA_EXPORTED',
                'PDPL_ANONYMIZATION_REQUEST',
                'PDPL_CONSENT_ACCEPTED',
                'PDPL_CONSENT_REVOKED'
            )
            OR (SELECT public.is_super_admin())
            OR (
                building_id IS NOT NULL
                AND building_id IN (SELECT public.get_user_accessible_staff_buildings())
            )
        )
    );

DROP POLICY IF EXISTS "audit_logs_read" ON public.audit_logs;
CREATE POLICY "audit_logs_read" ON public.audit_logs
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
        )
    );

-- building_amenities
DROP POLICY IF EXISTS "amenities_manage_admin" ON public.building_amenities;
CREATE POLICY "amenities_manage_admin" ON public.building_amenities
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
        )
    );

DROP POLICY IF EXISTS "amenities_read_tenant" ON public.building_amenities;
CREATE POLICY "amenities_read_tenant" ON public.building_amenities
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        building_id IS NULL
        OR (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_tenant_buildings())
    );

-- building_equipments
DROP POLICY IF EXISTS "building_equipments_manage" ON public.building_equipments;
CREATE POLICY "building_equipments_manage" ON public.building_equipments
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician']))
        )
    );

DROP POLICY IF EXISTS "building_equipments_read" ON public.building_equipments;
CREATE POLICY "building_equipments_read" ON public.building_equipments
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        building_id IS NULL
        OR (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_tenant_buildings())
    );

-- building_memberships
DROP POLICY IF EXISTS "building_memberships_manage_policy" ON public.building_memberships;
CREATE POLICY "building_memberships_manage_policy" ON public.building_memberships
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR building_id IN (
            SELECT b.id FROM public.buildings b
            WHERE public.has_building_role(b.id, ARRAY['manager', 'admin', 'owner'], (SELECT auth.uid()))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR building_id IN (
            SELECT b.id FROM public.buildings b
            WHERE public.has_building_role(b.id, ARRAY['manager', 'admin', 'owner'], (SELECT auth.uid()))
        )
    );

DROP POLICY IF EXISTS "building_memberships_read_policy" ON public.building_memberships;
CREATE POLICY "building_memberships_read_policy" ON public.building_memberships
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (user_id = (SELECT auth.uid()))
        OR building_id IN (SELECT public.get_user_accessible_buildings((SELECT auth.uid())))
    );

-- building_payment_configs
DROP POLICY IF EXISTS "Ban Quản Lý toàn quyền quản lý cấu hình SePay" ON public.building_payment_configs;
CREATE POLICY "Ban Quản Lý toàn quyền quản lý cấu hình SePay" ON public.building_payment_configs
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
    );

DROP POLICY IF EXISTS "Cho phép xem thông tin tài khoản ngân hàng tòa nhà" ON public.building_payment_configs;
CREATE POLICY "Cho phép xem thông tin tài khoản ngân hàng tòa nhà" ON public.building_payment_configs
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        is_active = true
        AND (
            (SELECT public.is_super_admin())
            OR building_id IN (SELECT public.get_user_accessible_tenant_buildings())
        )
    );

-- building_payment_secrets
DROP POLICY IF EXISTS "Chỉ Quản trị viên cấp cao mới xem được payment s" ON public.building_payment_secrets;
CREATE POLICY "Chỉ Quản trị viên cấp cao mới xem được payment s" ON public.building_payment_secrets
    AS PERMISSIVE FOR ALL TO authenticated
    USING ((SELECT public.is_super_admin()))
    WITH CHECK ((SELECT public.is_super_admin()));

-- building_rules
DROP POLICY IF EXISTS "building_rules_manage" ON public.building_rules;
CREATE POLICY "building_rules_manage" ON public.building_rules
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
        )
    );

DROP POLICY IF EXISTS "building_rules_read" ON public.building_rules;
CREATE POLICY "building_rules_read" ON public.building_rules
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        is_active = true
        AND (
            building_id IS NULL
            OR (SELECT public.is_super_admin())
            OR building_id IN (SELECT public.get_user_accessible_tenant_buildings())
        )
    );

-- building_staff
DROP POLICY IF EXISTS "building_staff_read_tenant" ON public.building_staff;
CREATE POLICY "building_staff_read_tenant" ON public.building_staff
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (building_id IN (SELECT public.get_user_accessible_buildings((SELECT auth.uid()))));

-- building_utility_rates
DROP POLICY IF EXISTS "utility_rates_manage" ON public.building_utility_rates;
CREATE POLICY "utility_rates_manage" ON public.building_utility_rates
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
        )
    );

DROP POLICY IF EXISTS "utility_rates_read" ON public.building_utility_rates;
CREATE POLICY "utility_rates_read" ON public.building_utility_rates
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        building_id IS NULL
        OR (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_tenant_buildings())
    );

-- buildings (CRITICAL FIX: om.organization_id = buildings.organization_id instead of om.organization_id = om.organization_id)
DROP POLICY IF EXISTS "buildings_manage_admin" ON public.buildings;
CREATE POLICY "buildings_manage_admin" ON public.buildings
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.organization_memberships om
            WHERE om.organization_id = buildings.organization_id
              AND om.user_id = (SELECT auth.uid())
              AND om.is_active = true
              AND om.org_role::text IN ('owner', 'admin')
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.organization_memberships om
            WHERE om.organization_id = buildings.organization_id
              AND om.user_id = (SELECT auth.uid())
              AND om.is_active = true
              AND om.org_role::text IN ('owner', 'admin')
        )
    );

DROP POLICY IF EXISTS "buildings_read_tenant" ON public.buildings;
CREATE POLICY "buildings_read_tenant" ON public.buildings
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (id IN (SELECT public.get_user_accessible_buildings((SELECT auth.uid()))));

-- credit_notes
DROP POLICY IF EXISTS "cn_manage_policy" ON public.credit_notes;
CREATE POLICY "cn_manage_policy" ON public.credit_notes
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
    );

DROP POLICY IF EXISTS "cn_read_policy" ON public.credit_notes;
CREATE POLICY "cn_read_policy" ON public.credit_notes
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
        OR EXISTS (
            SELECT 1 FROM public.residents_apartments ra
            WHERE ra.user_id = (SELECT auth.uid())
              AND ra.apartment_id = credit_notes.apartment_id
              AND COALESCE(ra.status, 'active') = 'active'
        )
    );

-- debt_risk_scores
DROP POLICY IF EXISTS "debt_risk_scores_staff_manage" ON public.debt_risk_scores;
CREATE POLICY "debt_risk_scores_staff_manage" ON public.debt_risk_scores
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
    );

-- dunning_actions
DROP POLICY IF EXISTS "dunning_actions_staff_manage" ON public.dunning_actions;
CREATE POLICY "dunning_actions_staff_manage" ON public.dunning_actions
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
    );

DROP POLICY IF EXISTS "dunning_actions_resident_read" ON public.dunning_actions;
CREATE POLICY "dunning_actions_resident_read" ON public.dunning_actions
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        EXISTS (
            SELECT 1 FROM public.residents_apartments ra
            WHERE ra.apartment_id = dunning_actions.apartment_id
              AND ra.user_id = (SELECT auth.uid())
              AND COALESCE(ra.status, 'active') = 'active'
        )
    );

-- emergency_contacts
DROP POLICY IF EXISTS "emergency_contacts_manage" ON public.emergency_contacts;
CREATE POLICY "emergency_contacts_manage" ON public.emergency_contacts
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
        )
    );

DROP POLICY IF EXISTS "emergency_contacts_read" ON public.emergency_contacts;
CREATE POLICY "emergency_contacts_read" ON public.emergency_contacts
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        building_id IS NULL
        OR (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_tenant_buildings())
    );

-- equipment_maintenance_tasks
DROP POLICY IF EXISTS "equipment_tasks_manage" ON public.equipment_maintenance_tasks;
CREATE POLICY "equipment_tasks_manage" ON public.equipment_maintenance_tasks
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.building_equipments be
            WHERE be.id = equipment_maintenance_tasks.equipment_id
              AND be.building_id IS NOT NULL
              AND be.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.building_equipments be
            WHERE be.id = equipment_maintenance_tasks.equipment_id
              AND be.building_id IS NOT NULL
              AND be.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician']))
        )
    );

DROP POLICY IF EXISTS "equipment_tasks_read" ON public.equipment_maintenance_tasks;
CREATE POLICY "equipment_tasks_read" ON public.equipment_maintenance_tasks
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.building_equipments be
            WHERE be.id = equipment_maintenance_tasks.equipment_id
              AND (be.building_id IS NULL OR be.building_id IN (SELECT public.get_user_accessible_tenant_buildings()))
        )
    );

-- fee_schedules
DROP POLICY IF EXISTS "fee_schedules_manage_admin" ON public.fee_schedules;
CREATE POLICY "fee_schedules_manage_admin" ON public.fee_schedules
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
        )
    );

DROP POLICY IF EXISTS "fee_schedules_read" ON public.fee_schedules;
CREATE POLICY "fee_schedules_read" ON public.fee_schedules
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        building_id IS NULL
        OR (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_tenant_buildings())
    );

-- fee_tier_policies
DROP POLICY IF EXISTS "ftp_manage_policy" ON public.fee_tier_policies;
CREATE POLICY "ftp_manage_policy" ON public.fee_tier_policies
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
        )
    );

DROP POLICY IF EXISTS "ftp_read_policy" ON public.fee_tier_policies;
CREATE POLICY "ftp_read_policy" ON public.fee_tier_policies
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        building_id IS NULL
        OR (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_tenant_buildings())
    );

-- handover_items
DROP POLICY IF EXISTS "handover_items_modify_policy" ON public.handover_items;
CREATE POLICY "handover_items_modify_policy" ON public.handover_items
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartment_handovers h
            WHERE h.id = handover_items.handover_id
              AND (
                  h.conducted_by = (SELECT auth.uid())
                  OR (
                      h.building_id IS NOT NULL
                      AND h.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'bql', 'staff', 'technician']))
                  )
              )
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartment_handovers h
            WHERE h.id = handover_items.handover_id
              AND (
                  h.conducted_by = (SELECT auth.uid())
                  OR (
                      h.building_id IS NOT NULL
                      AND h.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'bql', 'staff', 'technician']))
                  )
              )
        )
    );

DROP POLICY IF EXISTS "handover_items_select_policy" ON public.handover_items;
CREATE POLICY "handover_items_select_policy" ON public.handover_items
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartment_handovers h
            WHERE h.id = handover_items.handover_id
              AND (
                  h.conducted_by = (SELECT auth.uid())
                  OR h.resident_id = (SELECT auth.uid())
                  OR (
                      h.building_id IS NOT NULL
                      AND h.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'bql', 'staff', 'technician']))
                  )
              )
        )
    );

-- invoice_items
DROP POLICY IF EXISTS "invoice_items_write_admin" ON public.invoice_items;
CREATE POLICY "invoice_items_write_admin" ON public.invoice_items
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.invoices i
            JOIN public.apartments a ON a.id = i.apartment_id
            WHERE i.id = invoice_items.invoice_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.invoices i
            JOIN public.apartments a ON a.id = i.apartment_id
            WHERE i.id = invoice_items.invoice_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
        )
    );

DROP POLICY IF EXISTS "invoice_items_read" ON public.invoice_items;
CREATE POLICY "invoice_items_read" ON public.invoice_items
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.invoices i
            WHERE i.id = invoice_items.invoice_id
              AND i.apartment_id IN (SELECT public.get_user_accessible_apartments())
        )
    );

-- invoices
DROP POLICY IF EXISTS "invoices_write_admin" ON public.invoices;
CREATE POLICY "invoices_write_admin" ON public.invoices
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = invoices.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = invoices.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
        )
    );

DROP POLICY IF EXISTS "invoices_read" ON public.invoices;
CREATE POLICY "invoices_read" ON public.invoices
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR apartment_id IN (SELECT public.get_user_accessible_apartments())
    );

-- issue_comments
DROP POLICY IF EXISTS "users_insert_own_comments" ON public.issue_comments;
CREATE POLICY "users_insert_own_comments" ON public.issue_comments
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        user_id = (SELECT auth.uid())
        AND EXISTS (
            SELECT 1 FROM public.issue_reports ir
            WHERE ir.id = issue_comments.issue_report_id
              AND (
                  ir.reporter_id = (SELECT auth.uid())
                  OR (SELECT public.is_super_admin())
                  OR ir.apartment_id IN (SELECT public.get_user_accessible_apartments())
              )
        )
    );

DROP POLICY IF EXISTS "residents_view_own_comments" ON public.issue_comments;
CREATE POLICY "residents_view_own_comments" ON public.issue_comments
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        EXISTS (
            SELECT 1 FROM public.issue_reports ir
            WHERE ir.id = issue_comments.issue_report_id
              AND (
                  ir.reporter_id = (SELECT auth.uid())
                  OR (SELECT public.is_super_admin())
                  OR ir.apartment_id IN (SELECT public.get_user_accessible_apartments())
              )
        )
    );

-- issue_images
DROP POLICY IF EXISTS "issue_images_insert" ON public.issue_images;
CREATE POLICY "issue_images_insert" ON public.issue_images
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        EXISTS (
            SELECT 1 FROM public.issue_reports ir
            WHERE ir.id = issue_images.issue_report_id
              AND (
                  ir.reporter_id = (SELECT auth.uid())
                  OR (SELECT public.is_super_admin())
                  OR ir.apartment_id IN (SELECT public.get_user_accessible_apartments())
              )
        )
    );

DROP POLICY IF EXISTS "issue_images_read" ON public.issue_images;
CREATE POLICY "issue_images_read" ON public.issue_images
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        EXISTS (
            SELECT 1 FROM public.issue_reports ir
            WHERE ir.id = issue_images.issue_report_id
              AND (
                  ir.reporter_id = (SELECT auth.uid())
                  OR (SELECT public.is_super_admin())
                  OR ir.apartment_id IN (SELECT public.get_user_accessible_apartments())
              )
        )
    );

DROP POLICY IF EXISTS "issue_images_delete" ON public.issue_images;
CREATE POLICY "issue_images_delete" ON public.issue_images
    AS PERMISSIVE FOR DELETE TO authenticated
    USING (
        EXISTS (
            SELECT 1 FROM public.issue_reports ir
            LEFT JOIN public.apartments a ON a.id = ir.apartment_id
            WHERE ir.id = issue_images.issue_report_id
              AND (
                  (ir.reporter_id = (SELECT auth.uid()) AND ir.status = 'pending'::public.issue_status)
                  OR (SELECT public.is_super_admin())
                  OR a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
              )
        )
    );

-- issue_materials
DROP POLICY IF EXISTS "issue_materials_manage_tenant" ON public.issue_materials;
CREATE POLICY "issue_materials_manage_tenant" ON public.issue_materials
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.issue_reports ir
            JOIN public.apartments a ON a.id = ir.apartment_id
            WHERE ir.id = issue_materials.issue_report_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.issue_reports ir
            JOIN public.apartments a ON a.id = ir.apartment_id
            WHERE ir.id = issue_materials.issue_report_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician']))
        )
    );

DROP POLICY IF EXISTS "issue_materials_read_tenant" ON public.issue_materials;
CREATE POLICY "issue_materials_read_tenant" ON public.issue_materials
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        EXISTS (
            SELECT 1 FROM public.issue_reports ir
            WHERE ir.id = issue_materials.issue_report_id
              AND (
                  ir.reporter_id = (SELECT auth.uid())
                  OR (SELECT public.is_super_admin())
                  OR ir.apartment_id IN (SELECT public.get_user_accessible_apartments())
              )
        )
    );

-- issue_ratings
DROP POLICY IF EXISTS "issue_ratings_insert" ON public.issue_ratings;
CREATE POLICY "issue_ratings_insert" ON public.issue_ratings
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        (reporter_id = (SELECT auth.uid()) OR user_id = (SELECT auth.uid()))
        AND EXISTS (
            SELECT 1 FROM public.issue_reports ir
            WHERE ir.id = issue_ratings.issue_report_id
              AND (
                  ir.reporter_id = (SELECT auth.uid())
                  OR (SELECT public.is_super_admin())
                  OR ir.apartment_id IN (SELECT public.get_user_accessible_apartments())
              )
        )
    );

DROP POLICY IF EXISTS "issue_ratings_read" ON public.issue_ratings;
CREATE POLICY "issue_ratings_read" ON public.issue_ratings
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        reporter_id = (SELECT auth.uid())
        OR user_id = (SELECT auth.uid())
        OR (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.issue_reports ir
            WHERE ir.id = issue_ratings.issue_report_id
              AND ir.apartment_id IN (SELECT public.get_user_accessible_apartments())
        )
    );

DROP POLICY IF EXISTS "issue_ratings_update" ON public.issue_ratings;
CREATE POLICY "issue_ratings_update" ON public.issue_ratings
    AS PERMISSIVE FOR UPDATE TO authenticated
    USING (reporter_id = (SELECT auth.uid()) OR user_id = (SELECT auth.uid()))
    WITH CHECK (reporter_id = (SELECT auth.uid()) OR user_id = (SELECT auth.uid()));

-- issue_reports
DROP POLICY IF EXISTS "issue_reports_insert" ON public.issue_reports;
CREATE POLICY "issue_reports_insert" ON public.issue_reports
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (reporter_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "issue_reports_read" ON public.issue_reports;
CREATE POLICY "issue_reports_read" ON public.issue_reports
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        reporter_id = (SELECT auth.uid())
        OR (SELECT public.is_super_admin())
        OR apartment_id IN (SELECT public.get_user_accessible_apartments())
    );

DROP POLICY IF EXISTS "issue_reports_update" ON public.issue_reports;
CREATE POLICY "issue_reports_update" ON public.issue_reports
    AS PERMISSIVE FOR UPDATE TO authenticated
    USING (
        reporter_id = (SELECT auth.uid())
        OR (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = issue_reports.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
    )
    WITH CHECK (
        reporter_id = (SELECT auth.uid())
        OR (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = issue_reports.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
    );

DROP POLICY IF EXISTS "issue_reports_delete" ON public.issue_reports;
CREATE POLICY "issue_reports_delete" ON public.issue_reports
    AS PERMISSIVE FOR DELETE TO authenticated
    USING (
        (reporter_id = (SELECT auth.uid()) AND status = 'pending'::public.issue_status)
        OR (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = issue_reports.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
    );

-- maintenance_fund_transactions
DROP POLICY IF EXISTS "mft_write_tenant" ON public.maintenance_fund_transactions;
CREATE POLICY "mft_write_tenant" ON public.maintenance_fund_transactions
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR building_id IN (
            SELECT b.id FROM public.buildings b
            WHERE public.has_building_role(b.id, ARRAY['manager', 'accountant', 'admin'], (SELECT auth.uid()))
        )
    );

DROP POLICY IF EXISTS "mft_read_tenant" ON public.maintenance_fund_transactions;
CREATE POLICY "mft_read_tenant" ON public.maintenance_fund_transactions
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (building_id IN (SELECT public.get_user_accessible_buildings((SELECT auth.uid()))));

-- maintenance_funds
DROP POLICY IF EXISTS "maintenance_funds_manage_tenant" ON public.maintenance_funds;
CREATE POLICY "maintenance_funds_manage_tenant" ON public.maintenance_funds
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
        )
    );

DROP POLICY IF EXISTS "maintenance_funds_read_tenant" ON public.maintenance_funds;
CREATE POLICY "maintenance_funds_read_tenant" ON public.maintenance_funds
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        building_id IS NULL
        OR building_id IN (SELECT public.get_user_accessible_buildings((SELECT auth.uid())))
    );

DROP POLICY IF EXISTS "maintenance_funds_update_tenant" ON public.maintenance_funds;
CREATE POLICY "maintenance_funds_update_tenant" ON public.maintenance_funds
    AS PERMISSIVE FOR UPDATE TO authenticated
    USING (
        building_id IS NOT NULL
        AND building_id IN (
            SELECT b.id FROM public.buildings b
            WHERE public.has_building_role(b.id, ARRAY['manager', 'accountant', 'admin'], (SELECT auth.uid()))
        )
    );

-- maintenance_materials
DROP POLICY IF EXISTS "maintenance_materials_manage_tenant" ON public.maintenance_materials;
CREATE POLICY "maintenance_materials_manage_tenant" ON public.maintenance_materials
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician']))
        )
    );

DROP POLICY IF EXISTS "maintenance_materials_read_tenant" ON public.maintenance_materials;
CREATE POLICY "maintenance_materials_read_tenant" ON public.maintenance_materials
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        building_id IS NULL
        OR (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_tenant_buildings())
    );

-- meter_reading_submissions
DROP POLICY IF EXISTS "meter_submissions_insert" ON public.meter_reading_submissions;
CREATE POLICY "meter_submissions_insert" ON public.meter_reading_submissions
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        (
            submitted_by = (SELECT auth.uid())
            AND (
                (SELECT public.is_super_admin())
                OR apartment_id IN (SELECT public.get_user_accessible_apartments())
            )
        )
        OR (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = meter_reading_submissions.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
    );

DROP POLICY IF EXISTS "meter_submissions_read" ON public.meter_reading_submissions;
CREATE POLICY "meter_submissions_read" ON public.meter_reading_submissions
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        submitted_by = (SELECT auth.uid())
        OR (SELECT public.is_super_admin())
        OR apartment_id IN (SELECT public.get_user_accessible_apartments())
    );

DROP POLICY IF EXISTS "meter_submissions_update_admin" ON public.meter_reading_submissions;
CREATE POLICY "meter_submissions_update_admin" ON public.meter_reading_submissions
    AS PERMISSIVE FOR UPDATE TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = meter_reading_submissions.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = meter_reading_submissions.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
    );

-- notifications
DROP POLICY IF EXISTS "notifications_manager_all" ON public.notifications;
CREATE POLICY "notifications_manager_all" ON public.notifications
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'bql', 'accountant']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'bql', 'accountant']))
        )
    );

DROP POLICY IF EXISTS "notifications_user_select" ON public.notifications;
CREATE POLICY "notifications_user_select" ON public.notifications
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (user_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "notifications_user_update" ON public.notifications;
CREATE POLICY "notifications_user_update" ON public.notifications
    AS PERMISSIVE FOR UPDATE TO authenticated
    USING (user_id = (SELECT auth.uid()))
    WITH CHECK (user_id = (SELECT auth.uid()));

-- organization_memberships
DROP POLICY IF EXISTS "org_mem_read_policy" ON public.organization_memberships;
CREATE POLICY "org_mem_read_policy" ON public.organization_memberships
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        user_id = (SELECT auth.uid())
        OR organization_id IN (SELECT public.get_user_accessible_organizations((SELECT auth.uid())))
    );

-- organization_subscriptions
DROP POLICY IF EXISTS "org_subscriptions_admin_update" ON public.organization_subscriptions;
CREATE POLICY "org_subscriptions_admin_update" ON public.organization_subscriptions
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.organization_memberships om
            WHERE om.organization_id = organization_subscriptions.organization_id
              AND om.user_id = (SELECT auth.uid())
              AND om.is_active = true
              AND om.org_role::text IN ('org_owner', 'org_admin', 'owner', 'admin')
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.organization_memberships om
            WHERE om.organization_id = organization_subscriptions.organization_id
              AND om.user_id = (SELECT auth.uid())
              AND om.is_active = true
              AND om.org_role::text IN ('org_owner', 'org_admin', 'owner', 'admin')
        )
    );

DROP POLICY IF EXISTS "org_subscriptions_read_tenant" ON public.organization_subscriptions;
CREATE POLICY "org_subscriptions_read_tenant" ON public.organization_subscriptions
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (organization_id IN (SELECT public.get_user_accessible_organizations((SELECT auth.uid()))));

-- organizations (CRITICAL FIX: om.organization_id = organizations.id instead of om.organization_id = om.id)
DROP POLICY IF EXISTS "organizations_manage_owner" ON public.organizations;
CREATE POLICY "organizations_manage_owner" ON public.organizations
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.organization_memberships om
            WHERE om.organization_id = organizations.id
              AND om.user_id = (SELECT auth.uid())
              AND om.is_active = true
              AND om.org_role::text = 'owner'
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.organization_memberships om
            WHERE om.organization_id = organizations.id
              AND om.user_id = (SELECT auth.uid())
              AND om.is_active = true
              AND om.org_role::text = 'owner'
        )
    );

DROP POLICY IF EXISTS "organizations_read_tenant" ON public.organizations;
CREATE POLICY "organizations_read_tenant" ON public.organizations
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (id IN (SELECT public.get_user_accessible_organizations((SELECT auth.uid()))));

-- parcels
DROP POLICY IF EXISTS "Management and receptionists can manage all parcels" ON public.parcels;
CREATE POLICY "Management and receptionists can manage all parcels" ON public.parcels
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = parcels.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'staff', 'security', 'receptionist']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = parcels.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'staff', 'security', 'receptionist']))
        )
    );

DROP POLICY IF EXISTS "Residents can view their own apartment parcels" ON public.parcels;
CREATE POLICY "Residents can view their own apartment parcels" ON public.parcels
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        EXISTS (
            SELECT 1 FROM public.residents_apartments ra
            WHERE ra.user_id = (SELECT auth.uid())
              AND ra.apartment_id = parcels.apartment_id
              AND COALESCE(ra.status, 'active') = 'active'
        )
    );

-- parking_slots
DROP POLICY IF EXISTS "parking_slots_manage_admin" ON public.parking_slots;
CREATE POLICY "parking_slots_manage_admin" ON public.parking_slots
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician', 'security', 'receptionist']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician', 'security', 'receptionist']))
        )
    );

DROP POLICY IF EXISTS "parking_slots_read" ON public.parking_slots;
CREATE POLICY "parking_slots_read" ON public.parking_slots
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        building_id IS NULL
        OR (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_tenant_buildings())
    );

-- payment_transactions
DROP POLICY IF EXISTS "payment_transactions_insert" ON public.payment_transactions;
CREATE POLICY "payment_transactions_insert" ON public.payment_transactions
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            apartment_id IS NOT NULL
            AND EXISTS (
                SELECT 1 FROM public.apartments a
                WHERE a.id = payment_transactions.apartment_id
                  AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
            )
        )
    );

DROP POLICY IF EXISTS "payment_transactions_read" ON public.payment_transactions;
CREATE POLICY "payment_transactions_read" ON public.payment_transactions
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        user_id = (SELECT auth.uid())
        OR (SELECT public.is_super_admin())
        OR (
            apartment_id IS NOT NULL
            AND apartment_id IN (SELECT public.get_user_accessible_apartments())
        )
    );

DROP POLICY IF EXISTS "payment_transactions_manage_admin" ON public.payment_transactions;
CREATE POLICY "payment_transactions_manage_admin" ON public.payment_transactions
    AS PERMISSIVE FOR UPDATE TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            apartment_id IS NOT NULL
            AND EXISTS (
                SELECT 1 FROM public.apartments a
                WHERE a.id = payment_transactions.apartment_id
                  AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
            )
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            apartment_id IS NOT NULL
            AND EXISTS (
                SELECT 1 FROM public.apartments a
                WHERE a.id = payment_transactions.apartment_id
                  AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant']))
            )
        )
    );

-- petition_endorsements
DROP POLICY IF EXISTS "Residents can insert endorsement" ON public.petition_endorsements;
CREATE POLICY "Residents can insert endorsement" ON public.petition_endorsements
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        EXISTS (
            SELECT 1 FROM public.residents_apartments ra
            WHERE ra.user_id = (SELECT auth.uid())
              AND ra.apartment_id = petition_endorsements.apartment_id
              AND COALESCE(ra.status, 'active') = 'active'
        )
    );

DROP POLICY IF EXISTS "endorsements_read_tenant" ON public.petition_endorsements;
CREATE POLICY "endorsements_read_tenant" ON public.petition_endorsements
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        EXISTS (
            SELECT 1 FROM public.resident_petitions rp
            LEFT JOIN public.apartments a ON a.id = rp.apartment_id
            WHERE rp.id = petition_endorsements.petition_id
              AND (
                  COALESCE(rp.building_id, a.building_id) IS NULL
                  OR (SELECT public.is_super_admin())
                  OR COALESCE(rp.building_id, a.building_id) IN (SELECT public.get_user_accessible_tenant_buildings())
              )
        )
    );

-- poll_options
DROP POLICY IF EXISTS "Management can manage poll options" ON public.poll_options;
CREATE POLICY "Management can manage poll options" ON public.poll_options
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.polls p
            WHERE p.id = poll_options.poll_id
              AND p.building_id IS NOT NULL
              AND p.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.polls p
            WHERE p.id = poll_options.poll_id
              AND p.building_id IS NOT NULL
              AND p.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
        )
    );

DROP POLICY IF EXISTS "poll_options_read_tenant" ON public.poll_options;
CREATE POLICY "poll_options_read_tenant" ON public.poll_options
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.polls p
            WHERE p.id = poll_options.poll_id
              AND (p.building_id IS NULL OR p.building_id IN (SELECT public.get_user_accessible_tenant_buildings()))
        )
    );

-- poll_votes
DROP POLICY IF EXISTS "Residents can insert vote for own apartment" ON public.poll_votes;
CREATE POLICY "Residents can insert vote for own apartment" ON public.poll_votes
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        EXISTS (
            SELECT 1 FROM public.residents_apartments ra
            WHERE ra.user_id = (SELECT auth.uid())
              AND ra.apartment_id = poll_votes.apartment_id
              AND COALESCE(ra.status, 'active') = 'active'
        )
    );

DROP POLICY IF EXISTS "Residents view own apartment votes" ON public.poll_votes;
CREATE POLICY "Residents view own apartment votes" ON public.poll_votes
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR apartment_id IN (SELECT public.get_user_accessible_apartments())
    );

-- polls
DROP POLICY IF EXISTS "Management can manage polls" ON public.polls;
CREATE POLICY "Management can manage polls" ON public.polls
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
        )
    );

DROP POLICY IF EXISTS "polls_read_tenant" ON public.polls;
CREATE POLICY "polls_read_tenant" ON public.polls
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        building_id IS NULL
        OR (SELECT public.is_super_admin())
        OR building_id IN (SELECT public.get_user_accessible_tenant_buildings())
    );

-- resident_activations
DROP POLICY IF EXISTS "Management and admin can manage resident activations" ON public.resident_activations;
CREATE POLICY "Management and admin can manage resident activations" ON public.resident_activations
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            apartment_id IS NOT NULL
            AND EXISTS (
                SELECT 1 FROM public.apartments a
                WHERE a.id = resident_activations.apartment_id
                  AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'receptionist']))
            )
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            apartment_id IS NOT NULL
            AND EXISTS (
                SELECT 1 FROM public.apartments a
                WHERE a.id = resident_activations.apartment_id
                  AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'receptionist']))
            )
        )
    );

-- resident_petitions
DROP POLICY IF EXISTS "Residents can create petitions" ON public.resident_petitions;
CREATE POLICY "Residents can create petitions" ON public.resident_petitions
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        EXISTS (
            SELECT 1 FROM public.residents_apartments ra
            WHERE ra.user_id = (SELECT auth.uid())
              AND ra.apartment_id = resident_petitions.apartment_id
              AND COALESCE(ra.status, 'active') = 'active'
        )
    );

DROP POLICY IF EXISTS "petitions_read_tenant" ON public.resident_petitions;
CREATE POLICY "petitions_read_tenant" ON public.resident_petitions
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_tenant_buildings())
        )
        OR (
            apartment_id IS NOT NULL
            AND apartment_id IN (SELECT public.get_user_accessible_apartments())
        )
        OR (
            building_id IS NULL
            AND apartment_id IS NOT NULL
            AND EXISTS (
                SELECT 1 FROM public.apartments a
                WHERE a.id = resident_petitions.apartment_id
                  AND a.building_id IN (SELECT public.get_user_accessible_tenant_buildings())
            )
        )
    );

DROP POLICY IF EXISTS "Management can update petitions" ON public.resident_petitions;
CREATE POLICY "Management can update petitions" ON public.resident_petitions
    AS PERMISSIVE FOR UPDATE TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
        )
        OR (
            apartment_id IS NOT NULL
            AND EXISTS (
                SELECT 1 FROM public.apartments a
                WHERE a.id = resident_petitions.apartment_id
                  AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
            )
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
        )
        OR (
            apartment_id IS NOT NULL
            AND EXISTS (
                SELECT 1 FROM public.apartments a
                WHERE a.id = resident_petitions.apartment_id
                  AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
            )
        )
    );

-- residents_apartments
DROP POLICY IF EXISTS "residents_apartments_write_admin" ON public.residents_apartments;
CREATE POLICY "residents_apartments_write_admin" ON public.residents_apartments
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = residents_apartments.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = residents_apartments.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
        )
    );

DROP POLICY IF EXISTS "residents_apartments_read" ON public.residents_apartments;
CREATE POLICY "residents_apartments_read" ON public.residents_apartments
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        user_id = (SELECT auth.uid())
        OR (SELECT public.is_super_admin())
        OR apartment_id IN (SELECT public.get_user_accessible_apartments())
    );

-- role_change_log
DROP POLICY IF EXISTS "role_change_log_read_scoped" ON public.role_change_log;
CREATE POLICY "role_change_log_read_scoped" ON public.role_change_log
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR public.can_manage_target_user(target_user_id)
    );

-- role_delegations
DROP POLICY IF EXISTS "role_delegations_manage" ON public.role_delegations;
CREATE POLICY "role_delegations_manage" ON public.role_delegations
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
        )
    )
    WITH CHECK (
        (
            (SELECT public.is_super_admin())
            OR (
                building_id IS NOT NULL
                AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
            )
        )
        AND delegated_role <> 'admin'::public.user_role
    );

DROP POLICY IF EXISTS "role_delegations_read" ON public.role_delegations;
CREATE POLICY "role_delegations_read" ON public.role_delegations
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        delegator_id = (SELECT auth.uid())
        OR delegate_id = (SELECT auth.uid())
        OR (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner']))
        )
    );

-- system_runtime_config
DROP POLICY IF EXISTS "system_runtime_config_read" ON public.system_runtime_config;
CREATE POLICY "system_runtime_config_read" ON public.system_runtime_config
    AS PERMISSIVE FOR SELECT TO authenticated
    USING ((SELECT public.is_staff_or_management()));

-- user_fcm_tokens
DROP POLICY IF EXISTS "user_fcm_tokens_user_all" ON public.user_fcm_tokens;
CREATE POLICY "user_fcm_tokens_user_all" ON public.user_fcm_tokens
    AS PERMISSIVE FOR ALL TO authenticated
    USING (user_id = (SELECT auth.uid()))
    WITH CHECK (user_id = (SELECT auth.uid()));

-- user_pdpl_consents
DROP POLICY IF EXISTS "pdpl_consents_insert_own" ON public.user_pdpl_consents;
CREATE POLICY "pdpl_consents_insert_own" ON public.user_pdpl_consents
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (user_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "pdpl_consents_read_own_or_admin" ON public.user_pdpl_consents;
CREATE POLICY "pdpl_consents_read_own_or_admin" ON public.user_pdpl_consents
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        user_id = (SELECT auth.uid())
        OR (SELECT public.is_super_admin())
    );

-- users
DROP POLICY IF EXISTS "users_read_scoped" ON public.users;
CREATE POLICY "users_read_scoped" ON public.users
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        id = (SELECT auth.uid())
        OR (SELECT public.is_super_admin())
        OR id IN (
            SELECT ra_other.user_id
            FROM public.residents_apartments ra_me
            JOIN public.residents_apartments ra_other ON ra_other.apartment_id = ra_me.apartment_id
            WHERE ra_me.user_id = (SELECT auth.uid())
              AND COALESCE(ra_me.status, 'active') = 'active'
              AND COALESCE(ra_other.status, 'active') = 'active'
        )
        OR EXISTS (
            SELECT 1
            FROM public.residents_apartments ra
            JOIN public.apartments a ON a.id = ra.apartment_id
            WHERE ra.user_id = users.id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
        OR EXISTS (
            SELECT 1
            FROM public.building_memberships bm
            WHERE bm.user_id = users.id
              AND bm.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
    );

DROP POLICY IF EXISTS "users_update_own_or_admin" ON public.users;
CREATE POLICY "users_update_own_or_admin" ON public.users
    AS PERMISSIVE FOR UPDATE TO authenticated
    USING (
        id = (SELECT auth.uid())
        OR (SELECT public.is_super_admin())
        OR public.can_manage_target_user(id)
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            id = (SELECT auth.uid())
            AND role = (SELECT u.role FROM public.users u WHERE u.id = (SELECT auth.uid()))
            AND is_locked = (SELECT u.is_locked FROM public.users u WHERE u.id = (SELECT auth.uid()))
            AND is_active = (SELECT u.is_active FROM public.users u WHERE u.id = (SELECT auth.uid()))
        )
        OR (public.can_manage_target_user(id) AND role <> 'admin'::public.user_role)
    );

-- vehicles
DROP POLICY IF EXISTS "vehicles_manage_admin" ON public.vehicles;
CREATE POLICY "vehicles_manage_admin" ON public.vehicles
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        user_id = (SELECT auth.uid())
        OR (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = vehicles.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
    )
    WITH CHECK (
        user_id = (SELECT auth.uid())
        OR (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = vehicles.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
    );

DROP POLICY IF EXISTS "vehicles_read" ON public.vehicles;
CREATE POLICY "vehicles_read" ON public.vehicles
    AS PERMISSIVE FOR SELECT TO authenticated
    USING (
        user_id = (SELECT auth.uid())
        OR (SELECT public.is_super_admin())
        OR apartment_id IN (SELECT public.get_user_accessible_apartments())
    );

-- visitor_access_passes
DROP POLICY IF EXISTS "Management and guards can view and edit all visitor passes" ON public.visitor_access_passes;
CREATE POLICY "Management and guards can view and edit all visitor passes" ON public.visitor_access_passes
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = visitor_access_passes.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'staff', 'security', 'receptionist']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = visitor_access_passes.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'staff', 'security', 'receptionist']))
        )
    );

DROP POLICY IF EXISTS "Residents can view and create their own apartment visitor passe" ON public.visitor_access_passes;
CREATE POLICY "Residents can view and create their own apartment visitor passe" ON public.visitor_access_passes
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        host_user_id = (SELECT auth.uid())
        OR EXISTS (
            SELECT 1 FROM public.residents_apartments ra
            WHERE ra.user_id = (SELECT auth.uid())
              AND ra.apartment_id = visitor_access_passes.apartment_id
              AND COALESCE(ra.status, 'active') = 'active'
        )
    )
    WITH CHECK (
        host_user_id = (SELECT auth.uid())
        OR EXISTS (
            SELECT 1 FROM public.residents_apartments ra
            WHERE ra.user_id = (SELECT auth.uid())
              AND ra.apartment_id = visitor_access_passes.apartment_id
              AND COALESCE(ra.status, 'active') = 'active'
        )
    );

-- visitor_parking_tickets
DROP POLICY IF EXISTS "visitor_tickets_manage_admin" ON public.visitor_parking_tickets;
CREATE POLICY "visitor_tickets_manage_admin" ON public.visitor_parking_tickets
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician', 'security', 'receptionist', 'staff']))
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR (
            building_id IS NOT NULL
            AND building_id IN (SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'technician', 'security', 'receptionist', 'staff']))
        )
    );


-- ============================================================================
-- PART 4: FIX `public.user_buildings` CRASH & CONVERT 6 BATCH/BROADCAST RPCS TO SET-BASED
-- ============================================================================

-- 4.1 broadcast_announcement: single set-based INSERT ... SELECT + index-friendly payload check
CREATE OR REPLACE FUNCTION public.broadcast_announcement(p_announcement_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_is_service BOOLEAN := COALESCE(auth.jwt() ->> 'role', '') = 'service_role';
    v_ann RECORD;
    v_count INT := 0;
    v_total_recipients INT := 0;
    v_clean_target_val TEXT;
    v_building_id UUID;
BEGIN
    SELECT * INTO v_ann
    FROM public.announcements
    WHERE id = p_announcement_id;

    IF v_ann IS NULL THEN
        RETURN jsonb_build_object(
            'success', FALSE,
            'message', 'Không tìm thấy thông báo tương ứng.'
        );
    END IF;

    v_building_id := v_ann.building_id;

    IF NOT (
        v_is_service
        OR public.is_super_admin()
        OR (
            v_building_id IS NOT NULL
            AND public.is_building_staff(
                v_building_id,
                ARRAY['admin', 'management', 'manager', 'owner', 'staff', 'receptionist']
            )
        )
    ) THEN
        RAISE EXCEPTION 'Truy cập bị từ chối: Bạn không có quyền phát sóng thông báo cho tòa nhà này.'
            USING ERRCODE = '42501';
    END IF;

    v_clean_target_val := UPPER(TRIM(COALESCE(v_ann.target_value, v_ann.target_apartment, '')));

    WITH eligible_recipients AS (
        SELECT DISTINCT ON (u.id)
            u.id AS user_id,
            apt.id AS apartment_id,
            apt.building_id
        FROM public.users u
        JOIN public.residents_apartments ra ON u.id = ra.user_id
        JOIN public.apartments apt ON ra.apartment_id = apt.id
        WHERE u.is_active = TRUE
          AND COALESCE(ra.status, 'active') = 'active'
          AND (v_building_id IS NULL OR apt.building_id = v_building_id)
          AND (
              v_ann.target_type = 'all'
              OR (
                  v_ann.target_type IN ('block', 'block_a', 'block_b')
                  AND (
                      (v_ann.target_type = 'block' AND UPPER(apt.block) = v_clean_target_val)
                      OR (v_ann.target_type = 'block_a' AND (UPPER(apt.block) = 'A' OR apt.code ILIKE 'A%'))
                      OR (v_ann.target_type = 'block_b' AND (UPPER(apt.block) = 'B' OR apt.code ILIKE 'B%'))
                  )
              )
              OR (
                  v_ann.target_type = 'floor'
                  AND apt.floor = CASE
                      WHEN v_clean_target_val ~ '^[0-9]+$' THEN v_clean_target_val::INT
                      ELSE -1
                  END
              )
              OR (
                  v_ann.target_type = 'apartment'
                  AND UPPER(apt.code) = v_clean_target_val
              )
          )
        ORDER BY u.id, apt.code ASC
    ),
    inserted_rows AS (
        INSERT INTO public.notifications (
            id,
            building_id,
            user_id,
            apartment_id,
            title,
            body,
            type,
            payload,
            is_read,
            created_at
        )
        SELECT
            gen_random_uuid(),
            er.building_id,
            er.user_id,
            er.apartment_id,
            CASE
                WHEN v_ann.is_urgent THEN '[KHẨN CẤP] ' || v_ann.title
                ELSE v_ann.title
            END,
            v_ann.content,
            'announcement',
            jsonb_build_object(
                'announcement_id', v_ann.id,
                'category', v_ann.category,
                'is_urgent', v_ann.is_urgent,
                'event_start_at', v_ann.event_start_at,
                'event_end_at', v_ann.event_end_at,
                'hotline_contact', v_ann.hotline_contact
            ),
            FALSE,
            CURRENT_TIMESTAMP
        FROM eligible_recipients er
        WHERE NOT EXISTS (
            SELECT 1 FROM public.notifications n
            WHERE n.user_id = er.user_id
              AND (n.payload->>'announcement_id') = p_announcement_id::TEXT
        )
        RETURNING user_id
    )
    SELECT COUNT(*)::INT INTO v_count FROM inserted_rows;

    SELECT COUNT(DISTINCT user_id)::INT INTO v_total_recipients
    FROM public.notifications
    WHERE (payload->>'announcement_id') = p_announcement_id::TEXT;

    UPDATE public.announcements
    SET broadcast_count = v_total_recipients,
        updated_at = CURRENT_TIMESTAMP
    WHERE id = p_announcement_id
      AND broadcast_count IS DISTINCT FROM v_total_recipients;

    RETURN jsonb_build_object(
        'success', TRUE,
        'broadcast_count', v_count,
        'message', 'Đã phát sóng thông báo thành công tới ' || v_count || ' cư dân.'
    );
END;
$function$;

-- 4.2 mark_announcement_read: skip announcement counter write when already read
CREATE OR REPLACE FUNCTION public.mark_announcement_read(p_announcement_id uuid, p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_is_service BOOLEAN := COALESCE(auth.jwt() ->> 'role', '') = 'service_role';
    v_uid UUID := auth.uid();
    v_target_user_id UUID;
    v_updated_rows INT := 0;
BEGIN
    IF p_announcement_id IS NULL THEN
        RETURN jsonb_build_object('success', FALSE, 'message', 'Thiếu mã thông báo bắt buộc.');
    END IF;

    IF NOT v_is_service THEN
        IF v_uid IS NULL THEN
            RAISE EXCEPTION 'Yêu cầu đăng nhập để đánh dấu đã đọc thông báo.' USING ERRCODE = '42501';
        END IF;
        IF p_user_id IS NOT NULL AND p_user_id <> v_uid THEN
            RAISE EXCEPTION 'Truy cập bị từ chối: Không thể cập nhật trạng thái đọc của người dùng khác.'
                USING ERRCODE = '42501';
        END IF;
        v_target_user_id := v_uid;
    ELSE
        IF p_user_id IS NULL THEN
            RETURN jsonb_build_object('success', FALSE, 'message', 'Thiếu tham số p_user_id.');
        END IF;
        v_target_user_id := p_user_id;
    END IF;

    UPDATE public.notifications
    SET is_read = TRUE
    WHERE user_id = v_target_user_id
      AND (payload->>'announcement_id') = p_announcement_id::TEXT
      AND is_read = FALSE;

    GET DIAGNOSTICS v_updated_rows = ROW_COUNT;

    IF v_updated_rows > 0 THEN
        UPDATE public.announcements
        SET read_count = (
            SELECT COUNT(DISTINCT user_id)
            FROM public.notifications
            WHERE (payload->>'announcement_id') = p_announcement_id::TEXT
              AND is_read = TRUE
        ),
        updated_at = CURRENT_TIMESTAMP
        WHERE id = p_announcement_id;
    END IF;

    RETURN jsonb_build_object(
        'success', TRUE,
        'updated_count', v_updated_rows
    );
END;
$function$;

-- 4.3 validate_monthly_bulk_invoices: fix public.user_buildings 42P01 + single set-based query
CREATE OR REPLACE FUNCTION public.validate_monthly_bulk_invoices(
    p_period text,
    p_mgmt_rate numeric DEFAULT 10000,
    p_electric_rate numeric DEFAULT 3500,
    p_water_rate numeric DEFAULT 18000
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_is_service BOOLEAN := COALESCE(auth.jwt() ->> 'role', '') = 'service_role';
    v_is_super BOOLEAN := public.is_super_admin();
    v_required_roles TEXT[] := ARRAY['admin', 'management', 'manager', 'owner', 'accountant'];
    v_staff_buildings UUID[];
    v_total_scanned INTEGER := 0;
    v_valid_count INTEGER := 0;
    v_already_invoiced_count INTEGER := 0;
    v_total_estimated_amount NUMERIC := 0;
    v_valid_items JSONB := '[]'::jsonb;
    v_issues JSONB := '[]'::jsonb;
BEGIN
    IF NOT (v_is_service OR v_is_super) THEN
        SELECT array_agg(b_id) INTO v_staff_buildings
        FROM public.get_user_accessible_staff_buildings(v_required_roles) AS b_id;

        IF v_staff_buildings IS NULL OR array_length(v_staff_buildings, 1) IS NULL THEN
            RAISE EXCEPTION 'Chỉ Ban Quản Lý mới có quyền tiền kiểm tra hóa đơn hàng loạt' USING ERRCODE = '42501';
        END IF;
    END IF;

    WITH scoped_apts AS (
        SELECT
            a.id,
            a.code,
            COALESCE(a.area, 70) AS eff_area,
            a.building_id
        FROM public.apartments a
        WHERE a.is_empty = false
          AND (
              v_is_service
              OR v_is_super
              OR a.building_id = ANY(v_staff_buildings)
          )
    ),
    existing_invs AS (
        SELECT DISTINCT i.apartment_id
        FROM public.invoices i
        JOIN scoped_apts sa ON sa.id = i.apartment_id
        WHERE i.period = p_period
          AND i.status <> 'cancelled'
    ),
    latest_meters AS (
        SELECT DISTINCT ON (mrs.apartment_id)
            mrs.apartment_id,
            GREATEST(0, COALESCE(mrs.electric_consumed, 0)) AS elec_consumed,
            GREATEST(0, COALESCE(mrs.water_consumed, 0)) AS water_consumed
        FROM public.meter_reading_submissions mrs
        JOIN scoped_apts sa ON sa.id = mrs.apartment_id
        WHERE mrs.period = p_period
          AND mrs.status = 'approved'
        ORDER BY mrs.apartment_id, mrs.created_at DESC
    ),
    vehicle_counts AS (
        SELECT
            v.apartment_id,
            COUNT(*) FILTER (WHERE v.vehicle_type IN ('motorbike', 'motorcycle'))::INT AS motorbike_count,
            COUNT(*) FILTER (WHERE v.vehicle_type = 'car')::INT AS car_count
        FROM public.vehicles v
        JOIN scoped_apts sa ON sa.id = v.apartment_id
        WHERE v.status = 'approved'
        GROUP BY v.apartment_id
    ),
    evaluated AS (
        SELECT
            sa.id AS apartment_id,
            sa.code AS apartment_code,
            (ei.apartment_id IS NOT NULL) AS already_invoiced,
            (
                ROUND(sa.eff_area * p_mgmt_rate)
                + (COALESCE(vc.motorbike_count, 0) * 100000)
                + (COALESCE(vc.car_count, 0) * 1200000)
                + ROUND(COALESCE(lm.elec_consumed, 0) * p_electric_rate)
                + ROUND(COALESCE(lm.water_consumed, 0) * p_water_rate)
            ) AS total_amount
        FROM scoped_apts sa
        LEFT JOIN existing_invs ei ON ei.apartment_id = sa.id
        LEFT JOIN latest_meters lm ON lm.apartment_id = sa.id
        LEFT JOIN vehicle_counts vc ON vc.apartment_id = sa.id
    )
    SELECT
        COUNT(*)::INT,
        COUNT(*) FILTER (WHERE NOT already_invoiced)::INT,
        COUNT(*) FILTER (WHERE already_invoiced)::INT,
        COALESCE(SUM(total_amount) FILTER (WHERE NOT already_invoiced), 0),
        COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'apartment_id', apartment_id,
                    'apartment_code', apartment_code,
                    'total_amount', total_amount
                )
                ORDER BY apartment_code ASC
            ) FILTER (WHERE NOT already_invoiced),
            '[]'::jsonb
        ),
        COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'apartment_id', apartment_id,
                    'apartment_code', apartment_code,
                    'type', 'already_invoiced',
                    'message', 'Đã tồn tại hóa đơn cho kỳ ' || p_period
                )
                ORDER BY apartment_code ASC
            ) FILTER (WHERE already_invoiced),
            '[]'::jsonb
        )
    INTO
        v_total_scanned,
        v_valid_count,
        v_already_invoiced_count,
        v_total_estimated_amount,
        v_valid_items,
        v_issues
    FROM evaluated;

    RETURN jsonb_build_object(
        'success', true,
        'period', p_period,
        'total_scanned', v_total_scanned,
        'valid_count', v_valid_count,
        'already_invoiced_count', v_already_invoiced_count,
        'total_estimated_amount', v_total_estimated_amount,
        'valid_items', v_valid_items,
        'issues', v_issues
    );
END;
$function$;

-- 4.4 generate_valid_bulk_invoices: fix public.user_buildings 42P01 + single set-based INSERT
CREATE OR REPLACE FUNCTION public.generate_valid_bulk_invoices(
    p_period text,
    p_due_date timestamp with time zone,
    p_target_apartment_ids uuid[] DEFAULT NULL::uuid[],
    p_mgmt_rate numeric DEFAULT 10000,
    p_electric_rate numeric DEFAULT 3500,
    p_water_rate numeric DEFAULT 18000
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_is_service BOOLEAN := COALESCE(auth.jwt() ->> 'role', '') = 'service_role';
    v_is_super BOOLEAN := public.is_super_admin();
    v_required_roles TEXT[] := ARRAY['admin', 'management', 'manager', 'owner', 'accountant'];
    v_staff_buildings UUID[];
    v_accessible_buildings UUID[];
    v_invoices_created INTEGER := 0;
    v_skipped_count INTEGER := 0;
    v_total_amount NUMERIC := 0;
BEGIN
    IF NOT (v_is_service OR v_is_super) THEN
        SELECT array_agg(b_id) INTO v_staff_buildings
        FROM public.get_user_accessible_staff_buildings(v_required_roles) AS b_id;

        IF v_staff_buildings IS NULL OR array_length(v_staff_buildings, 1) IS NULL THEN
            RAISE EXCEPTION 'Chỉ Ban Quản Lý mới có quyền phát hành hóa đơn hàng loạt' USING ERRCODE = '42501';
        END IF;

        SELECT array_agg(b_id) INTO v_accessible_buildings
        FROM public.get_user_accessible_buildings(auth.uid()) AS b_id;
    END IF;

    WITH candidate_apts AS (
        SELECT
            a.id,
            a.code,
            COALESCE(a.area, 70) AS eff_area,
            a.building_id,
            (
                v_is_service
                OR v_is_super
                OR a.building_id = ANY(COALESCE(v_staff_buildings, ARRAY[]::UUID[]))
            ) AS is_staff_allowed,
            EXISTS (
                SELECT 1 FROM public.invoices inv
                WHERE inv.apartment_id = a.id
                  AND inv.period = p_period
                  AND inv.status <> 'cancelled'
            ) AS has_existing_invoice
        FROM public.apartments a
        WHERE a.is_empty = false
          AND (
              v_is_service
              OR v_is_super
              OR a.building_id = ANY(COALESCE(v_accessible_buildings, ARRAY[]::UUID[]))
          )
          AND (p_target_apartment_ids IS NULL OR a.id = ANY(p_target_apartment_ids))
    ),
    skip_stats AS (
        SELECT COUNT(*) FILTER (WHERE NOT is_staff_allowed OR has_existing_invoice)::INT AS skipped_cnt
        FROM candidate_apts
    ),
    eligible_apts AS (
        SELECT id, code, eff_area
        FROM candidate_apts
        WHERE is_staff_allowed AND NOT has_existing_invoice
        ORDER BY code ASC
    ),
    latest_meters AS (
        SELECT DISTINCT ON (mrs.apartment_id)
            mrs.apartment_id,
            GREATEST(0, COALESCE(mrs.electric_consumed, 0)) AS elec_consumed,
            GREATEST(0, COALESCE(mrs.water_consumed, 0)) AS water_consumed
        FROM public.meter_reading_submissions mrs
        JOIN eligible_apts ea ON ea.id = mrs.apartment_id
        WHERE mrs.period = p_period
          AND mrs.status = 'approved'
        ORDER BY mrs.apartment_id, mrs.created_at DESC
    ),
    vehicle_counts AS (
        SELECT
            v.apartment_id,
            COUNT(*) FILTER (WHERE v.vehicle_type IN ('motorbike', 'motorcycle'))::INT AS motorbike_count,
            COUNT(*) FILTER (WHERE v.vehicle_type = 'car')::INT AS car_count
        FROM public.vehicles v
        JOIN eligible_apts ea ON ea.id = v.apartment_id
        WHERE v.status = 'approved'
        GROUP BY v.apartment_id
    ),
    calculated AS (
        SELECT
            ea.id AS apartment_id,
            ea.eff_area,
            COALESCE(lm.elec_consumed, 0) AS elec_consumed,
            COALESCE(lm.water_consumed, 0) AS water_consumed,
            COALESCE(vc.motorbike_count, 0) AS motorbike_count,
            COALESCE(vc.car_count, 0) AS car_count,
            (
                ROUND(ea.eff_area * p_mgmt_rate)
                + (COALESCE(vc.motorbike_count, 0) * 100000)
                + (COALESCE(vc.car_count, 0) * 1200000)
                + ROUND(COALESCE(lm.elec_consumed, 0) * p_electric_rate)
                + ROUND(COALESCE(lm.water_consumed, 0) * p_water_rate)
            ) AS apt_total
        FROM eligible_apts ea
        LEFT JOIN latest_meters lm ON lm.apartment_id = ea.id
        LEFT JOIN vehicle_counts vc ON vc.apartment_id = ea.id
    ),
    inserted_invoices AS (
        INSERT INTO public.invoices (
            apartment_id,
            period,
            due_date,
            total_amount,
            status,
            created_at,
            updated_at
        )
        SELECT
            c.apartment_id,
            p_period,
            p_due_date::date,
            c.apt_total,
            'unpaid'::public.invoice_status,
            now(),
            now()
        FROM calculated c
        RETURNING id, apartment_id, total_amount
    ),
    inserted_items AS (
        INSERT INTO public.invoice_items (invoice_id, fee_type, unit_price, quantity)
        SELECT ii.id, items.fee_type, items.unit_price, items.quantity
        FROM inserted_invoices ii
        JOIN calculated c ON c.apartment_id = ii.apartment_id
        CROSS JOIN LATERAL (
            VALUES
                ('management'::varchar, p_mgmt_rate, c.eff_area),
                ('electricity'::varchar, p_electric_rate, c.elec_consumed),
                ('water'::varchar, p_water_rate, c.water_consumed)
        ) AS items(fee_type, unit_price, quantity)

        UNION ALL

        SELECT ii.id, 'parking_motorbike'::varchar, 100000::numeric, c.motorbike_count::numeric
        FROM inserted_invoices ii
        JOIN calculated c ON c.apartment_id = ii.apartment_id
        WHERE c.motorbike_count > 0

        UNION ALL

        SELECT ii.id, 'parking_car'::varchar, 1200000::numeric, c.car_count::numeric
        FROM inserted_invoices ii
        JOIN calculated c ON c.apartment_id = ii.apartment_id
        WHERE c.car_count > 0
        RETURNING id
    )
    SELECT
        (SELECT COUNT(*)::INT FROM inserted_invoices),
        (SELECT skipped_cnt FROM skip_stats),
        COALESCE((SELECT SUM(total_amount) FROM inserted_invoices), 0),
        (SELECT COUNT(*) FROM inserted_items)
    INTO v_invoices_created, v_skipped_count, v_total_amount;

    RETURN jsonb_build_object(
        'success', true,
        'period', p_period,
        'invoices_created', v_invoices_created,
        'skipped_count', v_skipped_count,
        'total_amount', v_total_amount,
        'message', 'Đã phát hành ' || v_invoices_created || ' hóa đơn thành công'
    );
END;
$function$;

-- 4.5 batch_import_meter_readings: single set-based CTE UPDATE + INSERT
CREATE OR REPLACE FUNCTION public.batch_import_meter_readings(
    p_building_id uuid,
    p_period text,
    p_readings jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_is_service BOOLEAN := COALESCE(auth.jwt() ->> 'role', '') = 'service_role';
    v_calling_user_id UUID := auth.uid();
    v_success_count INT := 0;
    v_imported_codes JSONB := '[]'::jsonb;
BEGIN
    IF p_building_id IS NULL THEN
        RAISE EXCEPTION 'Thiếu mã tòa nhà (p_building_id).' USING ERRCODE = '22023';
    END IF;

    IF NOT (
        v_is_service
        OR (
            v_calling_user_id IS NOT NULL
            AND public.is_building_staff(
                p_building_id,
                ARRAY['admin', 'management', 'manager', 'owner', 'accountant', 'technician', 'staff']
            )
        )
    ) THEN
        RAISE EXCEPTION 'Truy cập bị từ chối: Bạn không có quyền nhập chỉ số điện nước hàng loạt cho tòa nhà này.'
            USING ERRCODE = '42501';
    END IF;

    WITH raw_items AS (
        SELECT DISTINCT ON (UPPER(TRIM(elem->>'apartment_code')))
            UPPER(TRIM(elem->>'apartment_code')) AS apt_code,
            COALESCE((elem->>'electric_reading')::numeric, 0.0) AS elec_reading,
            COALESCE((elem->>'water_reading')::numeric, 0.0) AS water_reading,
            ord
        FROM jsonb_array_elements(COALESCE(p_readings, '[]'::jsonb)) WITH ORDINALITY AS t(elem, ord)
        WHERE TRIM(COALESCE(elem->>'apartment_code', '')) <> ''
        ORDER BY UPPER(TRIM(elem->>'apartment_code')), ord DESC
    ),
    matched_apts AS (
        SELECT
            a.id AS apartment_id,
            r.apt_code,
            r.elec_reading,
            r.water_reading,
            r.ord
        FROM raw_items r
        JOIN LATERAL (
            SELECT ap.id
            FROM public.apartments ap
            WHERE UPPER(ap.code) = r.apt_code
              AND ap.building_id = p_building_id
            LIMIT 1
        ) a ON TRUE
    ),
    existing_subs AS (
        SELECT DISTINCT ON (mrs.apartment_id)
            mrs.id AS submission_id,
            mrs.apartment_id
        FROM public.meter_reading_submissions mrs
        JOIN matched_apts ma ON ma.apartment_id = mrs.apartment_id
        WHERE mrs.period = p_period
          AND mrs.status <> 'cancelled'
        ORDER BY mrs.apartment_id, mrs.created_at DESC
    ),
    updated_rows AS (
        UPDATE public.meter_reading_submissions m
        SET electric_reading = ma.elec_reading,
            water_reading = ma.water_reading,
            status = 'approved'::public.meter_submission_status,
            reviewed_by = v_calling_user_id,
            reviewed_at = CURRENT_TIMESTAMP,
            updated_at = CURRENT_TIMESTAMP
        FROM matched_apts ma
        JOIN existing_subs es ON es.apartment_id = ma.apartment_id
        WHERE m.id = es.submission_id
        RETURNING ma.apt_code, ma.ord
    ),
    inserted_rows AS (
        INSERT INTO public.meter_reading_submissions (
            apartment_id,
            period,
            electric_reading,
            water_reading,
            status,
            submitted_by,
            reviewed_by,
            reviewed_at,
            created_at,
            updated_at
        )
        SELECT
            ma.apartment_id,
            p_period,
            ma.elec_reading,
            ma.water_reading,
            'approved'::public.meter_submission_status,
            COALESCE(v_calling_user_id, ma.apartment_id),
            v_calling_user_id,
            CURRENT_TIMESTAMP,
            CURRENT_TIMESTAMP,
            CURRENT_TIMESTAMP
        FROM matched_apts ma
        WHERE NOT EXISTS (
            SELECT 1 FROM existing_subs es WHERE es.apartment_id = ma.apartment_id
        )
        RETURNING apartment_id
    ),
    all_done AS (
        SELECT apt_code, ord FROM updated_rows
        UNION ALL
        SELECT ma.apt_code, ma.ord
        FROM inserted_rows ir
        JOIN matched_apts ma ON ma.apartment_id = ir.apartment_id
    )
    SELECT
        COUNT(*)::INT,
        COALESCE(jsonb_agg(apt_code ORDER BY ord ASC), '[]'::jsonb)
    INTO v_success_count, v_imported_codes
    FROM all_done;

    RETURN jsonb_build_object(
        'success', TRUE,
        'success_count', v_success_count,
        'imported_codes', v_imported_codes
    );
END;
$function$;

-- 4.6 send_invoice_dunning_notifications: fix public.user_buildings 42P01 + single set-based INSERT
CREATE OR REPLACE FUNCTION public.send_invoice_dunning_notifications(p_invoice_ids uuid[])
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_is_service BOOLEAN := COALESCE(auth.jwt() ->> 'role', '') = 'service_role';
    v_is_super BOOLEAN := public.is_super_admin();
    v_required_roles TEXT[] := ARRAY['admin', 'management', 'manager', 'owner', 'accountant'];
    v_staff_buildings UUID[];
    v_sent_count INT := 0;
    v_apt_count INT := 0;
BEGIN
    IF p_invoice_ids IS NULL OR array_length(p_invoice_ids, 1) IS NULL THEN
        RETURN jsonb_build_object('success', true, 'notifications_sent', 0, 'apartments_notified', 0);
    END IF;

    IF NOT (v_is_service OR v_is_super) THEN
        SELECT array_agg(b_id) INTO v_staff_buildings
        FROM public.get_user_accessible_staff_buildings(v_required_roles) AS b_id;

        IF v_staff_buildings IS NULL OR array_length(v_staff_buildings, 1) IS NULL THEN
            RAISE EXCEPTION 'Chỉ Ban Quản Lý hoặc Kế toán mới có quyền gửi thông báo nhắc nợ.' USING ERRCODE = '42501';
        END IF;
    END IF;

    WITH target_residents AS (
        SELECT DISTINCT
            i.id AS invoice_id,
            i.apartment_id,
            i.period,
            i.total_amount,
            a.code AS apt_code,
            a.building_id,
            ra.user_id
        FROM public.invoices i
        JOIN public.apartments a ON a.id = i.apartment_id
        JOIN public.residents_apartments ra ON ra.apartment_id = i.apartment_id
        WHERE i.id = ANY(p_invoice_ids)
          AND i.status NOT IN ('paid', 'cancelled')
          AND COALESCE(ra.status, 'active') = 'active'
          AND (
              v_is_service
              OR v_is_super
              OR (a.building_id IS NOT NULL AND a.building_id = ANY(v_staff_buildings))
          )
    ),
    inserted_notifications AS (
        INSERT INTO public.notifications (
            building_id,
            apartment_id,
            user_id,
            title,
            body,
            type,
            payload,
            is_read,
            created_at
        )
        SELECT
            tr.building_id,
            tr.apartment_id,
            tr.user_id,
            'Nhắc nợ hóa đơn kỳ ' || tr.period,
            'Hóa đơn căn hộ ' || tr.apt_code || ' kỳ ' || tr.period || ' số tiền ' || to_char(tr.total_amount, 'FM999,999,999,999') || ' đ đã đến hạn thanh toán. Kính đề nghị Quý cư dân thanh toán sớm.',
            'invoice_reminder',
            jsonb_build_object(
                'invoice_id', tr.invoice_id,
                'period', tr.period,
                'amount', tr.total_amount
            ),
            false,
            now()
        FROM target_residents tr
        RETURNING apartment_id
    )
    SELECT
        COUNT(*)::INT,
        COUNT(DISTINCT apartment_id)::INT
    INTO v_sent_count, v_apt_count
    FROM inserted_notifications;

    RETURN jsonb_build_object(
        'success', true,
        'notifications_sent', v_sent_count,
        'apartments_notified', v_apt_count
    );
END;
$function$;


-- ============================================================================
-- PART 5: TRIM 8 UNUSED / WRITE-HEAVY TABLES FROM `supabase_realtime`
-- ============================================================================

DO $$
DECLARE
    v_tbl TEXT;
BEGIN
    FOREACH v_tbl IN ARRAY ARRAY[
        '_applied_migrations',
        'amenity_bookings',
        'amenity_maintenance_windows',
        'building_rules',
        'emergency_contacts',
        'invoice_items',
        'issue_images',
        'meter_reading_submissions'
    ]
    LOOP
        IF EXISTS (
            SELECT 1
            FROM pg_publication_tables
            WHERE pubname = 'supabase_realtime'
              AND schemaname = 'public'
              AND tablename = v_tbl
        ) THEN
            EXECUTE format('ALTER PUBLICATION supabase_realtime DROP TABLE public.%I', v_tbl);
        END IF;
    END LOOP;
END $$;


-- ============================================================================
-- PART 6: REFRESH PLANNER STATISTICS ON CORE TABLES
-- ============================================================================

ANALYZE public.apartments;
ANALYZE public.invoices;
ANALYZE public.invoice_items;
ANALYZE public.payment_transactions;
ANALYZE public.notifications;
ANALYZE public.announcements;
ANALYZE public.issue_reports;
ANALYZE public.residents_apartments;
ANALYZE public.building_memberships;
ANALYZE public.organization_memberships;

COMMIT;
