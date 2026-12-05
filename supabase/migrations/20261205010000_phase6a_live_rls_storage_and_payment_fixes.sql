-- ============================================================================
-- MIGRATION #55 (Đợt 6A): Vá khẩn cấp DB Live, Storage RLS, Tài chính & RBAC
-- ============================================================================
-- 1. Sửa sai tên cột bảng role_delegations (delegate_id, is_revoked, starts_at, ends_at)
--    trong get_user_accessible_buildings() và has_building_role() (khắc phục lỗi 42703).
-- 2. Mở RLS payment_transactions_read / payment_transactions_manage_admin theo building_id
--    cho Kế toán/BQL đối soát giao dịch UNMATCHED; cô lập v_user_id theo v_verified_building_id;
--    cô lập reconcile_unmatched_payment_transaction theo tòa nhà; đồng bộ invoices.paid_amount.
-- 3. Cô lập v_finance_buildings trong get_building_dashboard_kpis(NULL) cho nhân sự đa vai trò.
-- 4. Khóa private + giới hạn MIME/dung lượng các bucket nhạy cảm và dọn policy Storage cũ.
-- ============================================================================

-- ============================================================================
-- PART 1: FIX role_delegations COLUMNS IN ACCESS HELPERS (P0 42703)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_user_accessible_buildings(
    p_user_id UUID DEFAULT auth.uid()
)
RETURNS SETOF UUID
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path TO 'public', 'pg_catalog'
AS $$
BEGIN
    IF p_user_id IS NULL THEN
        RETURN;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM public.users u
        WHERE u.id = p_user_id
          AND u.is_active = true
          AND u.is_locked = false
    ) THEN
        RETURN;
    END IF;

    IF (p_user_id = auth.uid()) AND NOT public.is_aal2_if_mfa_enrolled() THEN
        RETURN;
    END IF;

    IF EXISTS (
        SELECT 1 FROM public.users
        WHERE id = p_user_id
          AND role = 'admin'
          AND is_active = true
          AND is_locked = false
    ) THEN
        RETURN QUERY SELECT id FROM public.buildings;
        RETURN;
    END IF;

    RETURN QUERY
    SELECT DISTINCT bm.building_id
    FROM public.building_memberships bm
    WHERE bm.user_id = p_user_id
      AND bm.is_active = true
      AND (bm.expires_at IS NULL OR bm.expires_at > now())

    UNION

    SELECT DISTINCT b.id
    FROM public.buildings b
    JOIN public.organization_memberships om ON om.organization_id = b.organization_id
    WHERE om.user_id = p_user_id
      AND om.is_active = true
      AND om.org_role IN ('owner', 'admin')

    UNION

    SELECT DISTINCT rd.building_id
    FROM public.role_delegations rd
    WHERE rd.delegate_id = p_user_id
      AND COALESCE(rd.is_revoked, false) = false
      AND rd.building_id IS NOT NULL
      AND (rd.starts_at IS NULL OR rd.starts_at <= now())
      AND (rd.ends_at IS NULL OR rd.ends_at > now());
END;
$$;

CREATE OR REPLACE FUNCTION public.has_building_role(
    p_building_id UUID,
    p_required_roles TEXT[],
    p_user_id UUID DEFAULT auth.uid()
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path TO 'public', 'pg_catalog'
AS $$
BEGIN
    IF p_user_id IS NULL OR p_building_id IS NULL THEN
        RETURN false;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM public.users u
        WHERE u.id = p_user_id
          AND u.is_active = true
          AND u.is_locked = false
    ) THEN
        RETURN false;
    END IF;

    IF (p_user_id = auth.uid()) AND NOT public.is_aal2_if_mfa_enrolled() THEN
        RETURN false;
    END IF;

    IF EXISTS (
        SELECT 1 FROM public.users
        WHERE id = p_user_id
          AND role = 'admin'
          AND is_active = true
          AND is_locked = false
    ) THEN
        RETURN true;
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.buildings b
        JOIN public.organization_memberships om ON om.organization_id = b.organization_id
        WHERE b.id = p_building_id
          AND om.user_id = p_user_id
          AND om.is_active = true
          AND om.org_role IN ('owner', 'admin')
    ) THEN
        RETURN true;
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.building_memberships
        WHERE building_id = p_building_id
          AND user_id = p_user_id
          AND is_active = true
          AND (expires_at IS NULL OR expires_at > now())
          AND role::text = ANY(p_required_roles)
    ) THEN
        RETURN true;
    END IF;

    RETURN EXISTS (
        SELECT 1
        FROM public.role_delegations rd
        WHERE rd.building_id = p_building_id
          AND rd.delegate_id = p_user_id
          AND COALESCE(rd.is_revoked, false) = false
          AND (rd.starts_at IS NULL OR rd.starts_at <= now())
          AND (rd.ends_at IS NULL OR rd.ends_at > now())
          AND rd.delegated_role::text = ANY(p_required_roles)
    );
END;
$$;

-- ============================================================================
-- PART 2: PAYMENT TRANSACTIONS RLS, CROSS-TENANT WEBHOOK & PAID_AMOUNT SYNC
-- ============================================================================

DROP POLICY IF EXISTS "payment_transactions_read" ON public.payment_transactions;
CREATE POLICY "payment_transactions_read"
ON public.payment_transactions
FOR SELECT
TO authenticated
USING (
    user_id = (SELECT auth.uid())
    OR (SELECT public.is_super_admin())
    OR (
        apartment_id IS NOT NULL
        AND apartment_id IN (SELECT public.get_user_accessible_apartments())
    )
    OR (
        building_id IS NOT NULL
        AND building_id IN (
            SELECT public.get_user_accessible_staff_buildings(
                ARRAY['admin', 'management', 'manager', 'owner', 'accountant']
            )
        )
    )
);

DROP POLICY IF EXISTS "payment_transactions_manage_admin" ON public.payment_transactions;
CREATE POLICY "payment_transactions_manage_admin"
ON public.payment_transactions
FOR UPDATE
TO authenticated
USING (
    (SELECT public.is_super_admin())
    OR (
        apartment_id IS NOT NULL
        AND EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = payment_transactions.apartment_id
              AND a.building_id IN (
                  SELECT public.get_user_accessible_staff_buildings(
                      ARRAY['admin', 'management', 'manager', 'owner', 'accountant']
                  )
              )
        )
    )
    OR (
        building_id IS NOT NULL
        AND building_id IN (
            SELECT public.get_user_accessible_staff_buildings(
                ARRAY['admin', 'management', 'manager', 'owner', 'accountant']
            )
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
              AND a.building_id IN (
                  SELECT public.get_user_accessible_staff_buildings(
                      ARRAY['admin', 'management', 'manager', 'owner', 'accountant']
                  )
              )
        )
    )
    OR (
        building_id IS NOT NULL
        AND building_id IN (
            SELECT public.get_user_accessible_staff_buildings(
                ARRAY['admin', 'management', 'manager', 'owner', 'accountant']
            )
        )
    )
);

CREATE OR REPLACE FUNCTION public.process_sepay_webhook(
    p_payload JSONB,
    p_api_key TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_catalog
AS $$
DECLARE
    v_sepay_id TEXT;
    v_content TEXT;
    v_amount NUMERIC;
    v_transfer_type TEXT;
    v_account_number TEXT;
    v_expected_key TEXT;
    v_verified_building_id UUID;
    v_invoice RECORD;
    v_user_id UUID;
    v_receipt_number TEXT;
    v_txn_code TEXT;
    v_now TIMESTAMPTZ := NOW();
    v_prior_paid NUMERIC(15,2) := 0;
    v_cumulative_paid NUMERIC(15,2) := 0;
    v_excess NUMERIC(15,2) := 0;
BEGIN
    IF p_api_key IS NULL OR trim(p_api_key) = '' THEN
        INSERT INTO public.audit_logs (actor_id, action, entity_name, details, created_at)
        VALUES (NULL, 'SEPAY_WEBHOOK_REJECTED_NO_KEY', 'invoices',
            jsonb_build_object('reason', 'Thiếu API Key xác thực Webhook SePay', 'severity', 'CRITICAL', 'timestamp', v_now), v_now);
        RAISE EXCEPTION '401 Unauthorized: p_api_key không được cung cấp hoặc để trống.';
    END IF;

    v_transfer_type := LOWER(COALESCE(p_payload->>'transferType', 'in'));
    IF v_transfer_type = 'out' THEN
        RETURN jsonb_build_object('success', true, 'status', 'IGNORED_OUTGOING', 'message', 'Giao dịch chi tiền ra khỏi tài khoản, bỏ qua an toàn.');
    END IF;

    v_sepay_id := COALESCE(
        p_payload->>'id',
        p_payload->>'referenceCode',
        p_payload->>'gateway_transaction_id',
        p_payload->>'transaction_id'
    );

    IF v_sepay_id IS NULL OR trim(v_sepay_id) = '' THEN
        RAISE EXCEPTION 'Webhook payload SePay thiếu thông tin định danh giao dịch (id hoặc referenceCode)';
    END IF;

    PERFORM pg_advisory_xact_lock(hashtext('sepay:' || v_sepay_id));

    IF EXISTS (
        SELECT 1 FROM public.payment_transactions
        WHERE idempotency_key = v_sepay_id
          AND status IN ('SUCCESS', 'PARTIAL_PAID', 'OVERPAID', 'UNMATCHED')
    ) THEN
        RETURN jsonb_build_object('success', true, 'status', 'DUPLICATE', 'message', 'Giao dịch SePay này đã được ghi nhận trước đó.');
    END IF;

    v_content := COALESCE(p_payload->>'content', p_payload->>'description', '');
    v_amount := COALESCE((p_payload->>'transferAmount')::NUMERIC, (p_payload->>'amount')::NUMERIC, 0.0);

    IF v_amount <= 0 THEN
        RAISE EXCEPTION 'Số tiền giao dịch phải lớn hơn 0.';
    END IF;

    v_account_number := COALESCE(p_payload->>'accountNumber', p_payload->>'bank_account_number', p_payload->>'subAccount');

    IF v_account_number IS NOT NULL AND trim(v_account_number) <> '' THEN
        SELECT bpc.building_id, bps.sepay_api_key
        INTO v_verified_building_id, v_expected_key
        FROM public.building_payment_configs bpc
        JOIN public.building_payment_secrets bps ON bps.building_id = bpc.building_id
        WHERE bpc.is_active = true
          AND replace(bpc.bank_account_number, ' ', '') = replace(v_account_number, ' ', '')
        LIMIT 1;
    END IF;

    IF v_verified_building_id IS NULL THEN
        SELECT bps.building_id, bps.sepay_api_key
        INTO v_verified_building_id, v_expected_key
        FROM public.building_payment_secrets bps
        JOIN public.building_payment_configs bpc ON bpc.building_id = bps.building_id
        WHERE bpc.is_active = true
          AND bps.sepay_api_key IS NOT NULL
          AND extensions.digest(trim(bps.sepay_api_key), 'sha256') = extensions.digest(trim(p_api_key), 'sha256')
        LIMIT 1;
    END IF;

    IF v_verified_building_id IS NULL
       OR v_expected_key IS NULL
       OR extensions.digest(trim(v_expected_key), 'sha256') <> extensions.digest(trim(p_api_key), 'sha256')
    THEN
        INSERT INTO public.audit_logs (actor_id, building_id, action, entity_name, details, created_at)
        VALUES (NULL, v_verified_building_id, 'SEPAY_WEBHOOK_UNAUTHORIZED', 'invoices',
            jsonb_build_object('reason', 'API Key không hợp lệ hoặc số tài khoản ngân hàng không khớp.', 'severity', 'CRITICAL', 'timestamp', v_now), v_now);
        RAISE EXCEPTION '401 Unauthorized: API Key không hợp lệ hoặc số tài khoản ngân hàng không khớp.';
    END IF;

    v_txn_code := 'TXN_' || v_sepay_id || '_' || upper(substring(gen_random_uuid()::text, 1, 8));

    SELECT i.*, a.building_id AS invoice_building_id
    INTO v_invoice
    FROM public.invoices i
    JOIN public.apartments a ON i.apartment_id = a.id
    WHERE a.building_id = v_verified_building_id
      AND (
          (i.payment_code IS NOT NULL AND i.payment_code != '' AND v_content ILIKE '%' || replace(replace(i.payment_code, '%', '\%'), '_', '\_') || '%' ESCAPE '\')
          OR (i.lookup_code IS NOT NULL AND i.lookup_code != '' AND v_content ILIKE '%' || replace(replace(i.lookup_code, '%', '\%'), '_', '\_') || '%' ESCAPE '\')
          OR (p_payload->>'invoice_id' IS NOT NULL AND i.id::text = p_payload->>'invoice_id')
      )
    ORDER BY i.created_at DESC
    LIMIT 1
    FOR UPDATE OF i;

    IF EXISTS (
        SELECT 1 FROM public.payment_transactions
        WHERE idempotency_key = v_sepay_id
          AND status IN ('SUCCESS', 'PARTIAL_PAID', 'OVERPAID', 'UNMATCHED')
    ) THEN
        RETURN jsonb_build_object('success', true, 'status', 'DUPLICATE', 'message', 'Giao dịch SePay này đã được ghi nhận trước đó.');
    END IF;

    IF NOT FOUND THEN
        -- Chỉ chọn nhân sự thuộc chính v_verified_building_id (không rò sang tòa nhà khác)
        SELECT bm.user_id INTO v_user_id
        FROM public.building_memberships bm
        JOIN public.users u ON u.id = bm.user_id
        WHERE bm.building_id = v_verified_building_id
          AND bm.is_active = true
          AND bm.role::text IN ('admin', 'management', 'manager', 'owner', 'accountant')
          AND COALESCE(u.is_active, true) = true
          AND COALESCE(u.is_locked, false) = false
        ORDER BY bm.created_at ASC
        LIMIT 1;

        IF v_user_id IS NULL THEN
            SELECT id INTO v_user_id
            FROM public.users
            WHERE role = 'admin' AND COALESCE(is_active, true) = true
            LIMIT 1;
        END IF;

        INSERT INTO public.payment_transactions (
            reference_id, user_id, building_id, payment_type, payment_method,
            amount, status, idempotency_key, failure_reason, metadata, created_at, updated_at,
            type, transaction_code
        ) VALUES (
            gen_random_uuid(), v_user_id, v_verified_building_id, 'INVOICE', 'VIETQR',
            v_amount, 'UNMATCHED', v_sepay_id,
            'Không tìm thấy hóa đơn khớp với nội dung chuyển khoản SePay: ' || v_content,
            p_payload, v_now, v_now, 'INVOICE', v_txn_code
        );

        RETURN jsonb_build_object(
            'success', true,
            'status', 'UNMATCHED',
            'message', 'Không tìm thấy hóa đơn khớp với nội dung chuyển khoản SePay. Giao dịch được lưu để kế toán đối soát.'
        );
    END IF;

    SELECT user_id INTO v_user_id
    FROM public.residents_apartments
    WHERE apartment_id = v_invoice.apartment_id AND COALESCE(status, 'active') = 'active'
    LIMIT 1;

    IF v_user_id IS NULL THEN
        SELECT bm.user_id INTO v_user_id
        FROM public.building_memberships bm
        JOIN public.users u ON u.id = bm.user_id
        WHERE bm.building_id = v_verified_building_id
          AND bm.is_active = true
          AND bm.role::text IN ('admin', 'management', 'manager', 'owner', 'accountant')
          AND COALESCE(u.is_active, true) = true
          AND COALESCE(u.is_locked, false) = false
        ORDER BY bm.created_at ASC
        LIMIT 1;
    END IF;

    IF v_user_id IS NULL THEN
        SELECT id INTO v_user_id
        FROM public.users
        WHERE role = 'admin' AND COALESCE(is_active, true) = true
        LIMIT 1;
    END IF;

    v_receipt_number := 'REC-' || to_char(v_now AT TIME ZONE 'Asia/Ho_Chi_Minh', 'YYYYMMDD') || '-' || upper(substring(gen_random_uuid()::text, 1, 6));

    IF v_invoice.status = 'cancelled' THEN
        INSERT INTO public.payment_transactions (
            reference_id, invoice_id, user_id, apartment_id, building_id, payment_type,
            payment_method, amount, status, receipt_number, idempotency_key, failure_reason, metadata, created_at, updated_at,
            type, transaction_code
        ) VALUES (
            v_invoice.id, v_invoice.id, v_user_id, v_invoice.apartment_id, v_verified_building_id, 'INVOICE',
            'VIETQR', v_amount, 'UNMATCHED', v_receipt_number, v_sepay_id,
            'Hóa đơn đã bị hủy trước khi nhận chuyển khoản SePay', p_payload, v_now, v_now, 'INVOICE', v_txn_code
        );

        RETURN jsonb_build_object(
            'success', true,
            'status', 'UNMATCHED',
            'invoice_id', v_invoice.id,
            'message', 'Hóa đơn đã bị hủy. Giao dịch được ghi nhận để kế toán đối soát hoàn tiền.'
        );
    END IF;

    IF v_invoice.status = 'paid' THEN
        INSERT INTO public.payment_transactions (
            reference_id, invoice_id, user_id, apartment_id, building_id, payment_type,
            payment_method, amount, status, receipt_number, idempotency_key, metadata, created_at, updated_at,
            type, transaction_code
        ) VALUES (
            v_invoice.id, v_invoice.id, v_user_id, v_invoice.apartment_id, v_verified_building_id, 'INVOICE',
            'VIETQR', v_amount, 'OVERPAID', v_receipt_number, v_sepay_id, p_payload, v_now, v_now,
            'INVOICE', v_txn_code
        );

        PERFORM public.fn_credit_overpayment_to_ledger(
            v_invoice.invoice_building_id, v_invoice.apartment_id, v_invoice.id, v_invoice.period, v_amount, v_sepay_id
        );

        RETURN jsonb_build_object(
            'success', true,
            'status', 'OVERPAID',
            'invoice_id', v_invoice.id,
            'credited_excess', v_amount,
            'message', 'Hóa đơn đã thanh toán trước đó. Số tiền nộp thừa đã tự động ghi Có vào sổ cái căn hộ.'
        );
    END IF;

    SELECT COALESCE(SUM(amount), 0) INTO v_prior_paid
    FROM public.payment_transactions
    WHERE invoice_id = v_invoice.id
      AND status IN ('SUCCESS', 'PARTIAL_PAID');

    v_cumulative_paid := v_prior_paid + v_amount;

    IF v_cumulative_paid >= v_invoice.total_amount THEN
        UPDATE public.invoices
        SET status = 'paid',
            paid_amount = GREATEST(COALESCE(paid_amount, 0), v_invoice.total_amount),
            paid_at = v_now,
            payment_method = 'vietqr',
            payment_reference = v_sepay_id,
            receipt_number = v_receipt_number,
            updated_at = v_now
        WHERE id = v_invoice.id;

        INSERT INTO public.payment_transactions (
            reference_id, invoice_id, user_id, apartment_id, building_id, payment_type,
            payment_method, amount, status, receipt_number, idempotency_key, metadata, created_at, updated_at,
            type, transaction_code
        ) VALUES (
            v_invoice.id, v_invoice.id, v_user_id, v_invoice.apartment_id, v_verified_building_id, 'INVOICE',
            'VIETQR', v_amount, 'SUCCESS', v_receipt_number, v_sepay_id, p_payload, v_now, v_now,
            'INVOICE', v_txn_code
        );

        v_excess := v_cumulative_paid - v_invoice.total_amount;
        IF v_excess > 0 THEN
            PERFORM public.fn_credit_overpayment_to_ledger(
                v_invoice.invoice_building_id, v_invoice.apartment_id, v_invoice.id, v_invoice.period, v_excess, v_sepay_id
            );
        END IF;

        RETURN jsonb_build_object(
            'success', true,
            'status', 'SUCCESS',
            'invoice_id', v_invoice.id,
            'receipt_number', v_receipt_number,
            'credited_excess', v_excess,
            'message', 'Gạch nợ hóa đơn tự động qua SePay Webhook thành công.'
        );
    ELSE
        UPDATE public.invoices
        SET paid_amount = v_cumulative_paid,
            updated_at = v_now
        WHERE id = v_invoice.id;

        INSERT INTO public.payment_transactions (
            reference_id, invoice_id, user_id, apartment_id, building_id, payment_type,
            payment_method, amount, status, receipt_number, idempotency_key, metadata, created_at, updated_at,
            type, transaction_code
        ) VALUES (
            v_invoice.id, v_invoice.id, v_user_id, v_invoice.apartment_id, v_verified_building_id, 'INVOICE',
            'VIETQR', v_amount, 'PARTIAL_PAID', v_receipt_number, v_sepay_id, p_payload, v_now, v_now,
            'INVOICE', v_txn_code
        );

        RETURN jsonb_build_object(
            'success', true,
            'status', 'PARTIAL_PAID',
            'invoice_id', v_invoice.id,
            'received_amount', v_amount,
            'cumulative_paid', v_cumulative_paid,
            'expected_amount', v_invoice.total_amount,
            'message', 'Đã ghi nhận thanh toán một phần qua SePay.'
        );
    END IF;
EXCEPTION
    WHEN unique_violation THEN
        RETURN jsonb_build_object('success', true, 'status', 'DUPLICATE', 'message', 'Giao dịch SePay này đã được ghi nhận trước đó.');
END;
$$;

REVOKE ALL ON FUNCTION public.process_sepay_webhook(JSONB, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.process_sepay_webhook(JSONB, TEXT) TO service_role;

CREATE OR REPLACE FUNCTION public.process_bank_payment_webhook(
    p_payload JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_catalog
AS $$
DECLARE
    v_gateway_tx_id TEXT;
    v_content TEXT;
    v_payment_code TEXT;
    v_amount NUMERIC;
    v_gateway_method TEXT;
    v_verified_building_id UUID;
    v_invoice RECORD;
    v_user_id UUID;
    v_receipt_number TEXT;
    v_txn_code TEXT;
    v_now TIMESTAMPTZ := NOW();
    v_prior_paid NUMERIC(15,2) := 0;
    v_cumulative_paid NUMERIC(15,2) := 0;
    v_excess NUMERIC(15,2) := 0;
BEGIN
    v_gateway_tx_id := COALESCE(
        p_payload->>'gateway_transaction_id',
        p_payload->>'transaction_id',
        p_payload->>'reference',
        p_payload->>'id'
    );

    IF v_gateway_tx_id IS NULL OR trim(v_gateway_tx_id) = '' THEN
        RAISE EXCEPTION 'Webhook payload thiếu thông tin mã giao dịch ngân hàng (gateway_transaction_id)';
    END IF;

    PERFORM pg_advisory_xact_lock(hashtext('bank:' || v_gateway_tx_id));

    IF EXISTS (
        SELECT 1 FROM public.payment_transactions
        WHERE idempotency_key = v_gateway_tx_id
          AND status IN ('SUCCESS', 'PARTIAL_PAID', 'OVERPAID', 'UNMATCHED')
    ) THEN
        RETURN jsonb_build_object('success', true, 'status', 'DUPLICATE', 'message', 'Giao dịch này đã được ghi nhận trước đó.');
    END IF;

    v_content := COALESCE(p_payload->>'content', p_payload->>'description', '');
    v_payment_code := regexp_replace(COALESCE(p_payload->>'payment_code', ''), '_[0-9]{8}$', '');
    v_amount := COALESCE((p_payload->>'amount')::NUMERIC, 0.0);
    v_gateway_method := UPPER(COALESCE(NULLIF(p_payload->>'raw_gateway', ''), 'VIETQR'));
    v_txn_code := 'TXN_' || v_gateway_tx_id || '_' || upper(substring(gen_random_uuid()::text, 1, 6));

    IF NULLIF(p_payload->>'verified_building_id', '') IS NOT NULL THEN
        v_verified_building_id := (p_payload->>'verified_building_id')::UUID;
    END IF;

    IF v_amount <= 0 THEN
        RAISE EXCEPTION 'Số tiền giao dịch phải lớn hơn 0.';
    END IF;

    SELECT i.*, a.building_id AS invoice_building_id
    INTO v_invoice
    FROM public.invoices i
    JOIN public.apartments a ON a.id = i.apartment_id
    WHERE (v_verified_building_id IS NULL OR a.building_id = v_verified_building_id)
      AND (
          (v_payment_code != '' AND i.payment_code = v_payment_code)
          OR (i.payment_code IS NOT NULL AND i.payment_code != '' AND v_content ILIKE '%' || replace(replace(i.payment_code, '%', '\%'), '_', '\_') || '%' ESCAPE '\')
          OR (p_payload->>'invoice_id' IS NOT NULL AND i.id::text = p_payload->>'invoice_id')
      )
    ORDER BY i.created_at DESC
    LIMIT 1
    FOR UPDATE OF i;

    IF EXISTS (
        SELECT 1 FROM public.payment_transactions
        WHERE idempotency_key = v_gateway_tx_id
          AND status IN ('SUCCESS', 'PARTIAL_PAID', 'OVERPAID', 'UNMATCHED')
    ) THEN
        RETURN jsonb_build_object('success', true, 'status', 'DUPLICATE', 'message', 'Giao dịch này đã được ghi nhận trước đó.');
    END IF;

    IF NOT FOUND THEN
        IF v_verified_building_id IS NOT NULL THEN
            SELECT bm.user_id INTO v_user_id
            FROM public.building_memberships bm
            JOIN public.users u ON u.id = bm.user_id
            WHERE bm.building_id = v_verified_building_id
              AND bm.is_active = true
              AND bm.role::text IN ('admin', 'management', 'manager', 'owner', 'accountant')
              AND COALESCE(u.is_active, true) = true
              AND COALESCE(u.is_locked, false) = false
            ORDER BY bm.created_at ASC
            LIMIT 1;
        END IF;

        IF v_user_id IS NULL THEN
            SELECT id INTO v_user_id
            FROM public.users
            WHERE role = 'admin' AND COALESCE(is_active, true) = true
            LIMIT 1;
        END IF;

        INSERT INTO public.payment_transactions (
            reference_id, user_id, building_id, payment_type, payment_method,
            amount, status, idempotency_key, failure_reason, metadata, created_at, updated_at,
            type, transaction_code
        ) VALUES (
            gen_random_uuid(), v_user_id, v_verified_building_id, 'INVOICE', v_gateway_method,
            v_amount, 'UNMATCHED', v_gateway_tx_id,
            'Không tìm thấy hóa đơn khớp với nội dung: ' || v_content,
            p_payload, v_now, v_now, 'INVOICE', v_txn_code
        );
        RETURN jsonb_build_object('success', false, 'status', 'UNMATCHED', 'message', 'Không tìm thấy hóa đơn khớp.');
    END IF;

    IF v_verified_building_id IS NOT NULL AND v_invoice.invoice_building_id IS DISTINCT FROM v_verified_building_id THEN
        INSERT INTO public.audit_logs (actor_id, building_id, action, entity_name, entity_id, details, created_at)
        VALUES (NULL, v_invoice.invoice_building_id, 'VNPAY_IPN_CROSS_TENANT_BLOCKED', 'invoices', v_invoice.id,
            jsonb_build_object('verified_building_id', v_verified_building_id, 'invoice_building_id', v_invoice.invoice_building_id, 'gateway_tx_id', v_gateway_tx_id), v_now);
        RAISE EXCEPTION '403 Forbidden: Cổng thanh toán (TMN Code) không thuộc tòa nhà sở hữu hóa đơn này.';
    END IF;

    SELECT user_id INTO v_user_id
    FROM public.residents_apartments
    WHERE apartment_id = v_invoice.apartment_id AND COALESCE(status, 'active') = 'active'
    LIMIT 1;

    IF v_user_id IS NULL THEN
        SELECT bm.user_id INTO v_user_id
        FROM public.building_memberships bm
        JOIN public.users u ON u.id = bm.user_id
        WHERE bm.building_id = v_invoice.invoice_building_id
          AND bm.is_active = true
          AND bm.role::text IN ('admin', 'management', 'manager', 'owner', 'accountant')
          AND COALESCE(u.is_active, true) = true
          AND COALESCE(u.is_locked, false) = false
        ORDER BY bm.created_at ASC
        LIMIT 1;
    END IF;

    IF v_user_id IS NULL THEN
        SELECT id INTO v_user_id
        FROM public.users
        WHERE role = 'admin' AND COALESCE(is_active, true) = true
        LIMIT 1;
    END IF;

    v_receipt_number := 'REC-' || to_char(v_now AT TIME ZONE 'Asia/Ho_Chi_Minh', 'YYYYMMDD') || '-' || upper(substring(gen_random_uuid()::text, 1, 6));

    IF v_invoice.status = 'cancelled' THEN
        INSERT INTO public.payment_transactions (
            reference_id, invoice_id, user_id, apartment_id, building_id, payment_type,
            payment_method, amount, status, receipt_number, idempotency_key, failure_reason, metadata, created_at, updated_at,
            type, transaction_code
        ) VALUES (
            v_invoice.id, v_invoice.id, v_user_id, v_invoice.apartment_id, v_invoice.invoice_building_id, 'INVOICE',
            v_gateway_method, v_amount, 'UNMATCHED', v_receipt_number, v_gateway_tx_id,
            'Hóa đơn đã bị hủy trước khi nhận IPN', p_payload, v_now, v_now, 'INVOICE', v_txn_code
        );
        RETURN jsonb_build_object('success', false, 'status', 'UNMATCHED', 'message', 'Hóa đơn đã bị hủy, không thể gạch nợ.');
    END IF;

    IF v_invoice.status = 'paid' THEN
        INSERT INTO public.payment_transactions (
            reference_id, invoice_id, user_id, apartment_id, building_id, payment_type,
            payment_method, amount, status, receipt_number, idempotency_key, metadata, created_at, updated_at,
            type, transaction_code
        ) VALUES (
            v_invoice.id, v_invoice.id, v_user_id, v_invoice.apartment_id, v_invoice.invoice_building_id, 'INVOICE',
            v_gateway_method, v_amount, 'OVERPAID', v_receipt_number, v_gateway_tx_id, p_payload, v_now, v_now,
            'INVOICE', v_txn_code
        );

        PERFORM public.fn_credit_overpayment_to_ledger(
            v_invoice.invoice_building_id, v_invoice.apartment_id, v_invoice.id, v_invoice.period, v_amount, v_gateway_tx_id
        );

        RETURN jsonb_build_object('success', true, 'status', 'OVERPAID', 'invoice_id', v_invoice.id, 'credited_excess', v_amount,
            'message', 'Hóa đơn đã thanh toán trước đó. Phần tiền thừa đã tự động ghi Có vào sổ cái căn hộ.');
    END IF;

    SELECT COALESCE(SUM(amount), 0) INTO v_prior_paid
    FROM public.payment_transactions
    WHERE invoice_id = v_invoice.id
      AND status IN ('SUCCESS', 'PARTIAL_PAID');

    v_cumulative_paid := v_prior_paid + v_amount;

    IF v_cumulative_paid >= v_invoice.total_amount THEN
        UPDATE public.invoices
        SET status = 'paid',
            paid_amount = GREATEST(COALESCE(paid_amount, 0), v_invoice.total_amount),
            paid_at = v_now,
            payment_method = LOWER(v_gateway_method),
            payment_reference = v_gateway_tx_id,
            receipt_number = v_receipt_number,
            updated_at = v_now
        WHERE id = v_invoice.id;

        INSERT INTO public.payment_transactions (
            reference_id, invoice_id, user_id, apartment_id, building_id, payment_type,
            payment_method, amount, status, receipt_number, idempotency_key, metadata, created_at, updated_at,
            type, transaction_code
        ) VALUES (
            v_invoice.id, v_invoice.id, v_user_id, v_invoice.apartment_id, v_invoice.invoice_building_id, 'INVOICE',
            v_gateway_method, v_amount, 'SUCCESS', v_receipt_number, v_gateway_tx_id, p_payload, v_now, v_now,
            'INVOICE', v_txn_code
        );

        v_excess := v_cumulative_paid - v_invoice.total_amount;
        IF v_excess > 0 THEN
            PERFORM public.fn_credit_overpayment_to_ledger(
                v_invoice.invoice_building_id, v_invoice.apartment_id, v_invoice.id, v_invoice.period, v_excess, v_gateway_tx_id
            );
        END IF;

        RETURN jsonb_build_object(
            'success', true, 'status', 'SUCCESS', 'invoice_id', v_invoice.id,
            'receipt_number', v_receipt_number, 'credited_excess', v_excess,
            'message', 'Gạch nợ hóa đơn thành công.'
        );
    ELSE
        UPDATE public.invoices
        SET paid_amount = v_cumulative_paid,
            updated_at = v_now
        WHERE id = v_invoice.id;

        INSERT INTO public.payment_transactions (
            reference_id, invoice_id, user_id, apartment_id, building_id, payment_type,
            payment_method, amount, status, idempotency_key, failure_reason, metadata, created_at, updated_at,
            type, transaction_code
        ) VALUES (
            v_invoice.id, v_invoice.id, v_user_id, v_invoice.apartment_id, v_invoice.invoice_building_id, 'INVOICE',
            v_gateway_method, v_amount, 'PARTIAL_PAID', v_gateway_tx_id,
            'Nộp một phần: tổng hóa đơn ' || v_invoice.total_amount || ', lũy kế đã nhận ' || v_cumulative_paid,
            p_payload, v_now, v_now, 'INVOICE', v_txn_code
        );

        RETURN jsonb_build_object(
            'success', true, 'status', 'PARTIAL_PAID', 'invoice_id', v_invoice.id,
            'cumulative_paid', v_cumulative_paid, 'expected_amount', v_invoice.total_amount,
            'message', 'Đã ghi nhận thanh toán một phần.'
        );
    END IF;
EXCEPTION
    WHEN unique_violation THEN
        RETURN jsonb_build_object('success', true, 'status', 'DUPLICATE', 'message', 'Giao dịch này đã được ghi nhận trước đó.');
END;
$$;

REVOKE ALL ON FUNCTION public.process_bank_payment_webhook(JSONB) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.process_bank_payment_webhook(JSONB) TO service_role;

CREATE OR REPLACE FUNCTION public.reconcile_unmatched_payment_transaction(
    p_transaction_id uuid,
    p_invoice_id uuid,
    p_note text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_tx RECORD;
    v_inv RECORD;
    v_prior_paid NUMERIC(15,2) := 0;
    v_cumulative NUMERIC(15,2) := 0;
    v_excess NUMERIC(15,2) := 0;
    v_now TIMESTAMPTZ := now();
BEGIN
    SELECT * INTO v_tx FROM public.payment_transactions WHERE id = p_transaction_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Không tìm thấy giao dịch cần đối soát.';
    END IF;

    IF v_tx.status NOT IN ('UNMATCHED', 'PENDING') THEN
        RAISE EXCEPTION 'Giao dịch này đã được đối soát hoặc hoàn tất trước đó (status=%).', v_tx.status;
    END IF;

    SELECT i.*, a.building_id AS invoice_building_id INTO v_inv
    FROM public.invoices i
    JOIN public.apartments a ON a.id = i.apartment_id
    WHERE i.id = p_invoice_id
    FOR UPDATE OF i;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Không tìm thấy hóa đơn mục tiêu.';
    END IF;

    IF NOT public.is_building_staff(v_inv.invoice_building_id, ARRAY['admin', 'management', 'manager', 'owner', 'accountant']) THEN
        RAISE EXCEPTION 'Truy cập bị từ chối: Chỉ Kế toán hoặc Ban Quản Lý tòa nhà mới có quyền đối soát giao dịch.'
            USING ERRCODE = '42501';
    END IF;

    IF v_tx.building_id IS NOT NULL AND v_tx.building_id IS DISTINCT FROM v_inv.invoice_building_id THEN
        RAISE EXCEPTION 'Truy cập bị từ chối: Giao dịch thuộc tòa nhà khác với hóa đơn mục tiêu.'
            USING ERRCODE = '42501';
    END IF;

    IF v_inv.status IN ('paid', 'cancelled') THEN
        RAISE EXCEPTION 'Hóa đơn đang ở trạng thái % không thể ghép giao dịch.', v_inv.status;
    END IF;

    SELECT COALESCE(SUM(amount), 0) INTO v_prior_paid
    FROM public.payment_transactions
    WHERE invoice_id = p_invoice_id
      AND id != p_transaction_id
      AND status IN ('SUCCESS', 'PARTIAL_PAID');

    v_cumulative := v_prior_paid + COALESCE(v_tx.amount, 0);

    IF v_cumulative >= v_inv.total_amount THEN
        UPDATE public.invoices
        SET status = 'paid',
            paid_amount = GREATEST(COALESCE(paid_amount, 0), v_inv.total_amount),
            paid_at = v_now,
            payment_method = COALESCE(LOWER(v_tx.payment_method), 'vietqr'),
            payment_reference = 'MANUAL_MATCH_' || p_transaction_id::text,
            updated_at = v_now
        WHERE id = p_invoice_id;

        UPDATE public.payment_transactions
        SET status = 'SUCCESS',
            invoice_id = p_invoice_id,
            apartment_id = v_inv.apartment_id,
            building_id = COALESCE(building_id, v_inv.invoice_building_id),
            confirmed_by = auth.uid(),
            confirmed_at = v_now,
            metadata = COALESCE(metadata, '{}'::jsonb) || jsonb_build_object('reconcile_note', COALESCE(p_note, '')),
            updated_at = v_now
        WHERE id = p_transaction_id;

        v_excess := v_cumulative - v_inv.total_amount;
        IF v_excess > 0 THEN
            PERFORM public.fn_credit_overpayment_to_ledger(
                v_inv.invoice_building_id, v_inv.apartment_id, p_invoice_id, v_inv.period, v_excess, 'MANUAL_MATCH_' || p_transaction_id::text
            );
        END IF;

        RETURN jsonb_build_object('success', true, 'status', 'SUCCESS', 'credited_excess', v_excess, 'message', 'Đối soát và gạch nợ hóa đơn thành công.');
    ELSE
        UPDATE public.invoices
        SET paid_amount = v_cumulative,
            updated_at = v_now
        WHERE id = p_invoice_id;

        UPDATE public.payment_transactions
        SET status = 'PARTIAL_PAID',
            invoice_id = p_invoice_id,
            apartment_id = v_inv.apartment_id,
            building_id = COALESCE(building_id, v_inv.invoice_building_id),
            confirmed_by = auth.uid(),
            confirmed_at = v_now,
            metadata = COALESCE(metadata, '{}'::jsonb) || jsonb_build_object('reconcile_note', COALESCE(p_note, '')),
            updated_at = v_now
        WHERE id = p_transaction_id;

        RETURN jsonb_build_object('success', true, 'status', 'PARTIAL_PAID', 'cumulative_paid', v_cumulative, 'expected_amount', v_inv.total_amount,
            'message', 'Đã ghép giao dịch thanh toán một phần vào hóa đơn.');
    END IF;
END;
$function$;

-- Đồng bộ lại paid_amount cho các hóa đơn đã có giao dịch PARTIAL_PAID/paid nhưng bị thiếu trước đó
UPDATE public.invoices i
SET paid_amount = sub.paid_sum
FROM (
    SELECT
        inv.id AS invoice_id,
        CASE
            WHEN inv.status::text = 'paid' THEN GREATEST(COALESCE(inv.paid_amount, 0), inv.total_amount)
            ELSE LEAST(
                inv.total_amount,
                COALESCE(SUM(pt.amount) FILTER (WHERE pt.status IN ('SUCCESS', 'PARTIAL_PAID')), 0)
            )
        END AS paid_sum
    FROM public.invoices inv
    LEFT JOIN public.payment_transactions pt ON pt.invoice_id = inv.id
    WHERE inv.status::text <> 'cancelled'
    GROUP BY inv.id, inv.status, inv.paid_amount, inv.total_amount
) sub
WHERE i.id = sub.invoice_id
  AND COALESCE(i.paid_amount, 0) IS DISTINCT FROM sub.paid_sum
  AND sub.paid_sum > 0;

-- ============================================================================
-- PART 3: FIX get_building_dashboard_kpis(NULL) FINANCE BUILDING ISOLATION
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_building_dashboard_kpis(
    p_building_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_catalog
AS $$
DECLARE
    v_uid uuid := auth.uid();
    v_is_service_role boolean := (auth.role() = 'service_role');
    v_is_super boolean := false;
    v_can_view_finance boolean := false;
    v_allowed_buildings uuid[];
    v_target_buildings uuid[];
    v_finance_buildings uuid[];
    v_vn_now timestamp;
    v_current_period text;
    v_current_period_alt text;
    v_target_period text;
    v_target_period_alt text;
    v_has_current_invoices boolean := false;
    v_total_apartments integer := 0;
    v_empty_apartments integer := 0;
    v_occupied_apartments integer := 0;
    v_total_residents integer := 0;
    v_pending_issues_count integer := 0;
    v_in_progress_issues_count integer := 0;
    v_pending_link_requests_count integer := 0;
    v_pending_confirmation_invoices_count integer := 0;
    v_pending_meter_readings_count integer := 0;
    v_pending_anomaly_readings_count integer := 0;
    v_pending_vehicles_count integer := 0;
    v_financial_stats jsonb;
    v_revenue_trend jsonb;
BEGIN
    IF NOT v_is_service_role THEN
        IF v_uid IS NULL THEN
            RAISE EXCEPTION 'Yêu cầu đăng nhập để truy cập KPI tòa nhà'
                USING ERRCODE = '42501';
        END IF;

        IF NOT public.is_aal2_if_mfa_enrolled() THEN
            RAISE EXCEPTION 'Yêu cầu xác thực 2 yếu tố (AAL2) để truy cập KPI tòa nhà'
                USING ERRCODE = '42501';
        END IF;

        v_is_super := public.is_super_admin();

        IF p_building_id IS NOT NULL THEN
            IF NOT v_is_super AND NOT EXISTS (
                SELECT 1
                FROM public.get_user_accessible_staff_buildings() AS b(id)
                WHERE b.id = p_building_id
            ) THEN
                RAISE EXCEPTION 'Không có quyền truy cập KPI của tòa nhà này'
                    USING ERRCODE = '42501';
            END IF;
            v_target_buildings := ARRAY[p_building_id];
            v_can_view_finance := v_is_super OR EXISTS (
                SELECT 1
                FROM public.get_user_accessible_staff_buildings(
                    ARRAY['admin', 'management', 'manager', 'owner', 'accountant']
                ) AS fb(id)
                WHERE fb.id = p_building_id
            );
            v_finance_buildings := CASE WHEN v_can_view_finance THEN ARRAY[p_building_id] ELSE ARRAY[]::uuid[] END;
        ELSE
            IF v_is_super THEN
                v_target_buildings := NULL;
                v_finance_buildings := NULL;
                v_can_view_finance := true;
            ELSE
                SELECT ARRAY(
                    SELECT b.id
                    FROM public.get_user_accessible_staff_buildings() AS b(id)
                )
                INTO v_allowed_buildings;

                IF v_allowed_buildings IS NULL OR cardinality(v_allowed_buildings) = 0 THEN
                    IF NOT EXISTS (
                        SELECT 1
                        FROM public.users u
                        WHERE u.id = v_uid
                          AND u.role::text <> 'resident'
                          AND u.is_active = true
                          AND u.is_locked = false
                    ) THEN
                        RAISE EXCEPTION 'Không có quyền Ban Quản Lý để truy cập KPI hệ thống'
                            USING ERRCODE = '42501';
                    END IF;

                    v_target_buildings := ARRAY[]::uuid[];
                    v_finance_buildings := ARRAY[]::uuid[];
                    v_can_view_finance := false;
                ELSE
                    v_target_buildings := v_allowed_buildings;
                    SELECT COALESCE(ARRAY(
                        SELECT fb.id
                        FROM public.get_user_accessible_staff_buildings(
                            ARRAY['admin', 'management', 'manager', 'owner', 'accountant']
                        ) AS fb(id)
                    ), ARRAY[]::uuid[])
                    INTO v_finance_buildings;
                    v_can_view_finance := cardinality(v_finance_buildings) > 0;
                END IF;
            END IF;
        END IF;
    ELSE
        v_can_view_finance := true;
        IF p_building_id IS NOT NULL THEN
            v_target_buildings := ARRAY[p_building_id];
            v_finance_buildings := ARRAY[p_building_id];
        ELSE
            v_target_buildings := NULL;
            v_finance_buildings := NULL;
        END IF;
    END IF;

    v_vn_now := timezone('Asia/Ho_Chi_Minh', now());
    v_current_period := to_char(v_vn_now, 'MM/YYYY');
    v_current_period_alt := to_char(v_vn_now, 'YYYY-MM');

    IF v_target_buildings IS NOT NULL AND cardinality(v_target_buildings) = 0 THEN
        SELECT jsonb_agg(
            jsonb_build_object(
                'period', to_char(m_month, 'MM/YYYY'),
                'expected', 0,
                'collected', 0,
                'unpaid', 0
            )
            ORDER BY m_month
        )
        INTO v_revenue_trend
        FROM generate_series(
            date_trunc('month', v_vn_now) - interval '5 months',
            date_trunc('month', v_vn_now),
            interval '1 month'
        ) AS m_month;

        RETURN jsonb_build_object(
            'building_id', p_building_id,
            'current_period', v_current_period,
            'total_apartments', 0,
            'empty_apartments', 0,
            'occupied_apartments', 0,
            'total_residents', 0,
            'pending_issues_count', 0,
            'in_progress_issues_count', 0,
            'pending_link_requests_count', 0,
            'pending_confirmation_invoices_count', 0,
            'pending_meter_readings_count', 0,
            'pending_anomaly_readings_count', 0,
            'pending_vehicles_count', 0,
            'financial_stats', jsonb_build_object(
                'period', v_current_period,
                'total_expected', 0,
                'total_collected', 0,
                'total_unpaid', 0,
                'paid_count', 0,
                'unpaid_count', 0,
                'overdue_count', 0,
                'pending_confirmation_count', 0,
                'total_invoices', 0
            ),
            'revenue_trend', COALESCE(v_revenue_trend, '[]'::jsonb),
            'generated_at', now()
        );
    END IF;

    SELECT
        COUNT(*)::integer,
        COUNT(*) FILTER (WHERE COALESCE(a.is_empty, false) = true)::integer,
        COUNT(*) FILTER (WHERE COALESCE(a.is_empty, false) = false)::integer
    INTO v_total_apartments, v_empty_apartments, v_occupied_apartments
    FROM public.apartments a
    WHERE v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings);

    SELECT COUNT(DISTINCT ra.user_id)::integer
    INTO v_total_residents
    FROM public.residents_apartments ra
    JOIN public.apartments a ON a.id = ra.apartment_id
    WHERE COALESCE(ra.status, 'active') = 'active'
      AND (v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings));

    SELECT
        COUNT(*) FILTER (WHERE ir.status::text = 'pending')::integer,
        COUNT(*) FILTER (WHERE ir.status::text = 'in_progress')::integer
    INTO v_pending_issues_count, v_in_progress_issues_count
    FROM public.issue_reports ir
    JOIN public.apartments a ON a.id = ir.apartment_id
    WHERE v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings);

    SELECT COUNT(*)::integer
    INTO v_pending_link_requests_count
    FROM public.apartment_link_requests alr
    JOIN public.apartments a ON a.id = alr.apartment_id
    WHERE alr.status = 'pending'
      AND (v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings));

    SELECT COUNT(*)::integer
    INTO v_pending_meter_readings_count
    FROM public.meter_reading_submissions m
    JOIN public.apartments a ON a.id = m.apartment_id
    WHERE m.status = 'pending'
      AND (v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings));

    SELECT COUNT(*)::integer
    INTO v_pending_anomaly_readings_count
    FROM public.meter_reading_submissions m
    JOIN public.apartments a ON a.id = m.apartment_id
    WHERE m.status = 'pending'
      AND COALESCE(m.is_anomaly, false) = true
      AND (v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings));

    SELECT COUNT(*)::integer
    INTO v_pending_vehicles_count
    FROM public.vehicles v
    JOIN public.apartments a ON a.id = v.apartment_id
    WHERE v.status = 'pending'
      AND (v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings));

    IF NOT v_can_view_finance THEN
        v_target_period := v_current_period;
        v_pending_confirmation_invoices_count := 0;
        v_financial_stats := jsonb_build_object(
            'period', v_current_period,
            'total_expected', 0,
            'total_collected', 0,
            'total_unpaid', 0,
            'paid_count', 0,
            'unpaid_count', 0,
            'overdue_count', 0,
            'pending_confirmation_count', 0,
            'total_invoices', 0
        );
        v_revenue_trend := '[]'::jsonb;
    ELSE
        SELECT COUNT(*)::integer
        INTO v_pending_confirmation_invoices_count
        FROM public.invoices i
        JOIN public.apartments a ON a.id = i.apartment_id
        WHERE i.status::text IN ('pending_confirmation', 'under_review')
          AND (v_finance_buildings IS NULL OR a.building_id = ANY(v_finance_buildings));

        SELECT EXISTS (
            SELECT 1
            FROM public.invoices i
            JOIN public.apartments a ON a.id = i.apartment_id
            WHERE i.period IN (v_current_period, v_current_period_alt)
              AND i.status::text <> 'cancelled'
              AND (v_finance_buildings IS NULL OR a.building_id = ANY(v_finance_buildings))
        )
        INTO v_has_current_invoices;

        IF v_has_current_invoices THEN
            v_target_period := v_current_period;
            v_target_period_alt := v_current_period_alt;
        ELSE
            SELECT
                CASE
                    WHEN i.period ~ '^(19|20)\d{2}-(0[1-9]|1[0-2])$' THEN
                        split_part(i.period, '-', 2) || '/' || split_part(i.period, '-', 1)
                    ELSE i.period
                END
            INTO v_target_period
            FROM public.invoices i
            JOIN public.apartments a ON a.id = i.apartment_id
            WHERE i.status::text <> 'cancelled'
              AND (v_finance_buildings IS NULL OR a.building_id = ANY(v_finance_buildings))
            ORDER BY
                CASE
                    WHEN i.period ~ '^(0[1-9]|1[0-2])/(19|20)\d{2}$' THEN
                        make_date(split_part(i.period, '/', 2)::integer, split_part(i.period, '/', 1)::integer, 1)
                    WHEN i.period ~ '^(19|20)\d{2}-(0[1-9]|1[0-2])$' THEN
                        make_date(split_part(i.period, '-', 1)::integer, split_part(i.period, '-', 2)::integer, 1)
                    ELSE date_trunc('month', i.created_at)::date
                END DESC,
                i.created_at DESC
            LIMIT 1;

            v_target_period := COALESCE(v_target_period, v_current_period);
            IF v_target_period ~ '^(0[1-9]|1[0-2])/(19|20)\d{2}$' THEN
                v_target_period_alt := split_part(v_target_period, '/', 2) || '-' || split_part(v_target_period, '/', 1);
            ELSE
                v_target_period_alt := v_target_period;
            END IF;
        END IF;

        SELECT jsonb_build_object(
            'period', v_target_period,
            'total_expected', COALESCE(SUM(i.total_amount), 0),
            'total_collected', COALESCE(SUM(
                CASE
                    WHEN i.status::text = 'paid' THEN i.total_amount
                    ELSE COALESCE(i.paid_amount, 0)
                END
            ), 0),
            'total_unpaid', COALESCE(SUM(
                GREATEST(
                    i.total_amount - CASE
                        WHEN i.status::text = 'paid' THEN i.total_amount
                        ELSE COALESCE(i.paid_amount, 0)
                    END,
                    0
                )
            ), 0),
            'paid_count', COUNT(*) FILTER (WHERE i.status::text = 'paid'),
            'unpaid_count', COUNT(*) FILTER (
                WHERE i.status::text IN ('unpaid', 'pending')
                  AND (i.due_date IS NULL OR i.due_date >= v_vn_now::date)
            ),
            'overdue_count', COUNT(*) FILTER (
                WHERE i.status::text = 'overdue'
                   OR (i.status::text IN ('unpaid', 'pending') AND i.due_date < v_vn_now::date)
            ),
            'pending_confirmation_count', COUNT(*) FILTER (WHERE i.status::text IN ('pending_confirmation', 'under_review')),
            'total_invoices', COUNT(*)
        )
        INTO v_financial_stats
        FROM public.invoices i
        JOIN public.apartments a ON a.id = i.apartment_id
        WHERE i.period IN (v_target_period, v_target_period_alt)
          AND i.status::text <> 'cancelled'
          AND (v_finance_buildings IS NULL OR a.building_id = ANY(v_finance_buildings));

        WITH months AS (
            SELECT
                m_month,
                to_char(m_month, 'MM/YYYY') AS period_mm_yyyy,
                to_char(m_month, 'YYYY-MM') AS period_yyyy_mm
            FROM generate_series(
                date_trunc('month', v_vn_now) - interval '5 months',
                date_trunc('month', v_vn_now),
                interval '1 month'
            ) AS m_month
        ),
        agg AS (
            SELECT
                CASE
                    WHEN i.period ~ '^(19|20)\d{2}-(0[1-9]|1[0-2])$' THEN
                        split_part(i.period, '-', 2) || '/' || split_part(i.period, '-', 1)
                    ELSE i.period
                END AS normalized_period,
                COALESCE(SUM(i.total_amount), 0) AS expected,
                COALESCE(SUM(
                    CASE
                        WHEN i.status::text = 'paid' THEN i.total_amount
                        ELSE COALESCE(i.paid_amount, 0)
                    END
                ), 0) AS collected,
                COALESCE(SUM(
                    GREATEST(
                        i.total_amount - CASE
                            WHEN i.status::text = 'paid' THEN i.total_amount
                            ELSE COALESCE(i.paid_amount, 0)
                        END,
                        0
                    )
                ), 0) AS unpaid
            FROM public.invoices i
            JOIN public.apartments a ON a.id = i.apartment_id
            WHERE i.status::text <> 'cancelled'
              AND (v_finance_buildings IS NULL OR a.building_id = ANY(v_finance_buildings))
              AND i.period IN (
                  SELECT period_mm_yyyy FROM months
                  UNION ALL
                  SELECT period_yyyy_mm FROM months
              )
            GROUP BY 1
        )
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'period', m.period_mm_yyyy,
                    'expected', COALESCE(a.expected, 0),
                    'collected', COALESCE(a.collected, 0),
                    'unpaid', COALESCE(a.unpaid, 0)
                )
                ORDER BY m.m_month
            ),
            '[]'::jsonb
        )
        INTO v_revenue_trend
        FROM months m
        LEFT JOIN agg a
          ON a.normalized_period = m.period_mm_yyyy;
    END IF;

    RETURN jsonb_build_object(
        'building_id', p_building_id,
        'current_period', v_target_period,
        'total_apartments', v_total_apartments,
        'empty_apartments', v_empty_apartments,
        'occupied_apartments', v_occupied_apartments,
        'total_residents', v_total_residents,
        'pending_issues_count', v_pending_issues_count,
        'in_progress_issues_count', v_in_progress_issues_count,
        'pending_link_requests_count', v_pending_link_requests_count,
        'pending_confirmation_invoices_count', v_pending_confirmation_invoices_count,
        'pending_meter_readings_count', v_pending_meter_readings_count,
        'pending_anomaly_readings_count', v_pending_anomaly_readings_count,
        'pending_vehicles_count', v_pending_vehicles_count,
        'financial_stats', v_financial_stats,
        'revenue_trend', v_revenue_trend,
        'generated_at', now()
    );
END;
$$;

-- ============================================================================
-- PART 4: HARDEN STORAGE BUCKETS & POLICIES (PDPL 2026)
-- ============================================================================

UPDATE storage.buckets
SET public = false,
    file_size_limit = 10485760,
    allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp', 'image/heic', 'application/pdf']
WHERE id IN ('issue-images', 'meter-readings', 'handover-docs', 'vehicle-docs');

UPDATE storage.buckets
SET file_size_limit = 5242880,
    allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp']
WHERE id = 'avatars';

DROP POLICY IF EXISTS "Public Read issue-images" ON storage.objects;
DROP POLICY IF EXISTS "Authenticated Read Access" ON storage.objects;
DROP POLICY IF EXISTS "Authenticated Insert issue-images" ON storage.objects;
DROP POLICY IF EXISTS "Public Read meter-readings" ON storage.objects;
DROP POLICY IF EXISTS "Authenticated Insert meter-readings" ON storage.objects;
DROP POLICY IF EXISTS "Authenticated Insert avatars" ON storage.objects;
DROP POLICY IF EXISTS "handover_docs_insert_policy" ON storage.objects;

DROP POLICY IF EXISTS "issue_images_resident_read" ON storage.objects;
CREATE POLICY "issue_images_resident_read"
ON storage.objects
FOR SELECT
TO authenticated
USING (
    bucket_id = 'issue-images'
    AND (
        owner = (SELECT auth.uid())
        OR (SELECT public.is_super_admin())
        OR (storage.foldername(name))[1] = (SELECT auth.uid())::text
        OR EXISTS (
            SELECT 1 FROM public.issue_reports ir
            WHERE ir.id::text = (storage.foldername(objects.name))[1]
              AND ir.apartment_id IN (SELECT public.get_user_accessible_apartments())
        )
    )
);

DROP POLICY IF EXISTS "avatars_insert_own" ON storage.objects;
CREATE POLICY "avatars_insert_own"
ON storage.objects
FOR INSERT
TO authenticated
WITH CHECK (
    bucket_id = 'avatars'
    AND (
        (storage.foldername(name))[1] = (SELECT auth.uid())::text
        OR name LIKE (SELECT auth.uid())::text || '%'
    )
);

DROP POLICY IF EXISTS "handover_docs_insert_scoped" ON storage.objects;
CREATE POLICY "handover_docs_insert_scoped"
ON storage.objects
FOR INSERT
TO authenticated
WITH CHECK (
    bucket_id = 'handover-docs'
    AND (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.building_memberships bm
            WHERE bm.user_id = (SELECT auth.uid())
              AND bm.is_active = true
              AND bm.role::text IN ('admin', 'management', 'manager', 'owner', 'staff', 'technician')
        )
        OR EXISTS (
            SELECT 1 FROM public.apartment_handovers h
            WHERE h.resident_id = (SELECT auth.uid())
              AND (
                  name LIKE 'signatures/' || h.id::text || '_%'
                  OR name LIKE 'photos/' || h.id::text || '/%'
              )
        )
    )
);
