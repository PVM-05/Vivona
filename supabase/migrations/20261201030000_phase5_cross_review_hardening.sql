-- ============================================================================
-- Migration #54: Phase 5 Pre-Release Security, Concurrency & Schema Hardening
-- Date: 2026-12-01
-- Addresses all P0/P1/P2 findings from Cross-Review Audit:
--   1. Schema drift fixes (equipment_maintenance_tasks.technician_id,
--      vehicles.registered_by, building_payment_configs.vnpay_tmn_code/vnpay_is_active,
--      notifications.pushed_at, payment_transactions.building_id + backfill).
--   2. Unique idempotency_key index + active TMN uniqueness + transaction locks in
--      process_sepay_webhook & process_bank_payment_webhook.
--   3. Harden RLS helper functions (is_active, is_locked, is_aal2_if_mfa_enrolled,
--      role_delegations) + fix cross-tenant/self-approval policies + sequence/RPC ACLs.
--   4. Fix batch_import_meter_readings FK 23503 & JSONB guards, get_building_dashboard_kpis
--      double-counting/regex/financial RBAC, generate_valid_bulk_invoices &
--      generate_resident_activation_codes delegation support, YYMM payment code,
--      broadcast_announcement FOR UPDATE lock, and restore 3 Realtime tables.
-- ============================================================================

BEGIN;

-- ============================================================================
-- PART 1: SCHEMA DRIFT, BACKFILL & PAYMENT INTEGRITY INDEXES
-- ============================================================================

ALTER TABLE public.equipment_maintenance_tasks
    ADD COLUMN IF NOT EXISTS technician_id UUID REFERENCES public.users(id) ON DELETE SET NULL;

ALTER TABLE public.vehicles
    ADD COLUMN IF NOT EXISTS registered_by UUID REFERENCES public.users(id) ON DELETE SET NULL;

ALTER TABLE public.building_payment_configs
    ADD COLUMN IF NOT EXISTS vnpay_tmn_code TEXT;

ALTER TABLE public.building_payment_configs
    ADD COLUMN IF NOT EXISTS vnpay_is_active BOOLEAN DEFAULT false;

ALTER TABLE public.notifications
    ADD COLUMN IF NOT EXISTS pushed_at TIMESTAMPTZ;

ALTER TABLE public.payment_transactions
    ADD COLUMN IF NOT EXISTS building_id UUID REFERENCES public.buildings(id) ON DELETE SET NULL;

-- Backfill building_id từ apartments cho các giao dịch cũ
UPDATE public.payment_transactions pt
SET building_id = a.building_id
FROM public.apartments a
WHERE pt.apartment_id = a.id
  AND pt.building_id IS NULL
  AND a.building_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_payment_transactions_building_created
    ON public.payment_transactions (building_id, created_at DESC);

-- Khử trùng idempotency_key nếu từng có bản ghi trùng lặp trước khi tạo UNIQUE INDEX
WITH ranked_txns AS (
    SELECT
        id,
        idempotency_key,
        ROW_NUMBER() OVER (
            PARTITION BY idempotency_key
            ORDER BY
                CASE status
                    WHEN 'SUCCESS' THEN 1
                    WHEN 'PARTIAL_PAID' THEN 2
                    WHEN 'OVERPAID' THEN 3
                    WHEN 'UNMATCHED' THEN 4
                    ELSE 5
                END,
                created_at ASC,
                id ASC
        ) AS rn
    FROM public.payment_transactions
    WHERE idempotency_key IS NOT NULL
)
UPDATE public.payment_transactions pt
SET idempotency_key = NULL
FROM ranked_txns r
WHERE pt.id = r.id
  AND r.rn > 1;

CREATE UNIQUE INDEX IF NOT EXISTS uq_payment_transactions_idempotency_key
    ON public.payment_transactions (idempotency_key)
    WHERE idempotency_key IS NOT NULL;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM public.building_payment_configs
        WHERE vnpay_tmn_code IS NOT NULL
          AND is_active = true
          AND vnpay_is_active = true
        GROUP BY vnpay_tmn_code
        HAVING COUNT(*) > 1
    ) THEN
        CREATE UNIQUE INDEX IF NOT EXISTS uq_building_payment_configs_active_tmn
            ON public.building_payment_configs (vnpay_tmn_code)
            WHERE vnpay_tmn_code IS NOT NULL AND is_active = true AND vnpay_is_active = true;
    END IF;
END $$;

-- ============================================================================
-- PART 2: SECURITY HELPER HARDENING & PRIVILEGE HYGIENE
-- ============================================================================

REVOKE ALL ON SEQUENCE public.apartment_ledger_entry_code_seq FROM PUBLIC, anon;
REVOKE ALL ON SEQUENCE public.credit_note_code_seq FROM PUBLIC, anon;
REVOKE ALL ON SEQUENCE public.parcel_code_seq FROM PUBLIC, anon;
REVOKE ALL ON SEQUENCE public.visitor_pass_code_seq FROM PUBLIC, anon;
REVOKE ALL ON SEQUENCE public.invoice_receipt_number_seq FROM PUBLIC, anon;

DO $$
BEGIN
    IF to_regprocedure('public.complete_resident_activation(text,text,text,uuid,text)') IS NOT NULL THEN
        REVOKE ALL ON FUNCTION public.complete_resident_activation(text, text, text, uuid, text) FROM PUBLIC, anon;
        GRANT EXECUTE ON FUNCTION public.complete_resident_activation(text, text, text, uuid, text) TO authenticated, service_role;
    END IF;
END $$;

CREATE OR REPLACE FUNCTION public.get_user_accessible_organizations(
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
        RETURN QUERY SELECT id FROM public.organizations;
        RETURN;
    END IF;

    RETURN QUERY
    SELECT organization_id
    FROM public.organization_memberships
    WHERE user_id = p_user_id AND is_active = true;
END;
$$;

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
    WHERE rd.delegate_user_id = p_user_id
      AND rd.is_active = true
      AND rd.building_id IS NOT NULL
      AND (rd.starts_at IS NULL OR rd.starts_at <= now())
      AND (rd.expires_at IS NULL OR rd.expires_at > now());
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
          AND rd.delegate_user_id = p_user_id
          AND rd.is_active = true
          AND (rd.starts_at IS NULL OR rd.starts_at <= now())
          AND (rd.expires_at IS NULL OR rd.expires_at > now())
          AND rd.delegated_role::text = ANY(p_required_roles)
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_user_accessible_apartments()
RETURNS SETOF uuid
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_uid UUID := auth.uid();
BEGIN
    IF v_uid IS NULL THEN
        RETURN;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM public.users u
        WHERE u.id = v_uid
          AND u.is_active = true
          AND u.is_locked = false
    ) THEN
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
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_uid UUID := auth.uid();
BEGIN
    IF v_uid IS NULL THEN
        RETURN;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM public.users u
        WHERE u.id = v_uid
          AND u.is_active = true
          AND u.is_locked = false
    ) THEN
        RETURN;
    END IF;

    IF public.is_super_admin() THEN
        RETURN QUERY SELECT id FROM public.buildings;
        RETURN;
    END IF;

    RETURN QUERY
    SELECT public.get_user_accessible_staff_buildings()

    UNION

    SELECT DISTINCT a.building_id
    FROM public.residents_apartments ra
    JOIN public.apartments a ON a.id = ra.apartment_id
    WHERE ra.user_id = v_uid
      AND COALESCE(ra.status, 'active') = 'active'
      AND a.building_id IS NOT NULL;
END;
$function$;

-- ============================================================================
-- PART 3: HARDEN RLS POLICIES (CROSS-TENANT & SELF-APPROVAL FIXES)
-- ============================================================================

DROP POLICY IF EXISTS "maintenance_funds_update_tenant" ON public.maintenance_funds;

DROP POLICY IF EXISTS "building_memberships_manage_policy" ON public.building_memberships;
CREATE POLICY "building_memberships_manage_policy" ON public.building_memberships
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR building_id IN (
            SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner'])
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR building_id IN (
            SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner'])
        )
    );

DROP POLICY IF EXISTS "mft_write_tenant" ON public.maintenance_fund_transactions;
CREATE POLICY "mft_write_tenant" ON public.maintenance_fund_transactions
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR building_id IN (
            SELECT public.get_user_accessible_staff_buildings(ARRAY['admin', 'management', 'manager', 'owner', 'accountant'])
        )
    );

-- vehicles: tách staff vs cư dân chống tự duyệt status='approved' hoặc ghi chéo tòa nhà
DROP POLICY IF EXISTS "vehicles_manage_admin" ON public.vehicles;
DROP POLICY IF EXISTS "vehicles_resident_insert" ON public.vehicles;
DROP POLICY IF EXISTS "vehicles_resident_delete" ON public.vehicles;
CREATE POLICY "vehicles_manage_admin" ON public.vehicles
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = vehicles.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = vehicles.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
    );

CREATE POLICY "vehicles_resident_insert" ON public.vehicles
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        user_id = (SELECT auth.uid())
        AND status = 'pending'
        AND apartment_id IN (SELECT public.get_user_accessible_apartments())
    );

CREATE POLICY "vehicles_resident_delete" ON public.vehicles
    AS PERMISSIVE FOR DELETE TO authenticated
    USING (
        user_id = (SELECT auth.uid())
        AND status = 'pending'
        AND apartment_id IN (SELECT public.get_user_accessible_apartments())
    );

-- amenity_bookings: khóa apartment ownership & không cho cư dân sửa payment_status/fee_amount trực tiếp
DROP POLICY IF EXISTS "amenity_bookings_insert_resident" ON public.amenity_bookings;
CREATE POLICY "amenity_bookings_insert_resident" ON public.amenity_bookings
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        booked_by = (SELECT auth.uid())
        AND apartment_id IN (SELECT public.get_user_accessible_apartments())
        AND EXISTS (
            SELECT 1
            FROM public.apartments a
            JOIN public.building_amenities ba ON ba.id = amenity_bookings.amenity_id
            WHERE a.id = amenity_bookings.apartment_id
              AND ba.building_id = a.building_id
        )
    );

DROP POLICY IF EXISTS "amenity_bookings_update" ON public.amenity_bookings;
CREATE POLICY "amenity_bookings_update" ON public.amenity_bookings
    AS PERMISSIVE FOR UPDATE TO authenticated
    USING (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = amenity_bookings.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
    )
    WITH CHECK (
        (SELECT public.is_super_admin())
        OR EXISTS (
            SELECT 1 FROM public.apartments a
            WHERE a.id = amenity_bookings.apartment_id
              AND a.building_id IN (SELECT public.get_user_accessible_staff_buildings())
        )
    );

-- issue_reports_insert: bắt buộc thuộc căn hộ của user
DROP POLICY IF EXISTS "issue_reports_insert" ON public.issue_reports;
CREATE POLICY "issue_reports_insert" ON public.issue_reports
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        reporter_id = (SELECT auth.uid())
        AND apartment_id IN (SELECT public.get_user_accessible_apartments())
    );

-- visitor_access_passes: đổi OR -> AND trên ghi của cư dân
DROP POLICY IF EXISTS "Residents can view and create their own apartment visitor passe" ON public.visitor_access_passes;
CREATE POLICY "Residents can view and create their own apartment visitor passe" ON public.visitor_access_passes
    AS PERMISSIVE FOR ALL TO authenticated
    USING (
        host_user_id = (SELECT auth.uid())
        AND apartment_id IN (SELECT public.get_user_accessible_apartments())
    )
    WITH CHECK (
        host_user_id = (SELECT auth.uid())
        AND apartment_id IN (SELECT public.get_user_accessible_apartments())
    );

-- petition_endorsements, poll_votes, resident_petitions: ràng buộc actor + cùng building
DROP POLICY IF EXISTS "Residents can insert endorsement" ON public.petition_endorsements;
CREATE POLICY "Residents can insert endorsement" ON public.petition_endorsements
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        user_id = (SELECT auth.uid())
        AND EXISTS (
            SELECT 1
            FROM public.residents_apartments ra
            JOIN public.apartments a ON a.id = ra.apartment_id
            JOIN public.resident_petitions rp ON rp.id = petition_endorsements.petition_id
            LEFT JOIN public.apartments rpa ON rpa.id = rp.apartment_id
            WHERE ra.user_id = (SELECT auth.uid())
              AND ra.apartment_id = petition_endorsements.apartment_id
              AND COALESCE(ra.status, 'active') = 'active'
              AND (
                  COALESCE(rp.building_id, rpa.building_id) IS NULL
                  OR COALESCE(rp.building_id, rpa.building_id) = a.building_id
              )
        )
    );

DROP POLICY IF EXISTS "Residents can insert vote for own apartment" ON public.poll_votes;
CREATE POLICY "Residents can insert vote for own apartment" ON public.poll_votes
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        voter_user_id = (SELECT auth.uid())
        AND EXISTS (
            SELECT 1
            FROM public.residents_apartments ra
            JOIN public.apartments a ON a.id = ra.apartment_id
            JOIN public.polls p ON p.id = poll_votes.poll_id
            WHERE ra.user_id = (SELECT auth.uid())
              AND ra.apartment_id = poll_votes.apartment_id
              AND COALESCE(ra.status, 'active') = 'active'
              AND (p.building_id IS NULL OR p.building_id = a.building_id)
        )
    );

DROP POLICY IF EXISTS "Residents can create petitions" ON public.resident_petitions;
CREATE POLICY "Residents can create petitions" ON public.resident_petitions
    AS PERMISSIVE FOR INSERT TO authenticated
    WITH CHECK (
        author_user_id = (SELECT auth.uid())
        AND EXISTS (
            SELECT 1
            FROM public.residents_apartments ra
            JOIN public.apartments a ON a.id = ra.apartment_id
            WHERE ra.user_id = (SELECT auth.uid())
              AND ra.apartment_id = resident_petitions.apartment_id
              AND COALESCE(ra.status, 'active') = 'active'
              AND (resident_petitions.building_id IS NULL OR resident_petitions.building_id = a.building_id)
        )
    );

-- ============================================================================
-- PART 4: CONCURRENCY-SAFE WEBHOOK RPCS (ADVISORY LOCK + UNIQUE + BUILDING_ID)
-- ============================================================================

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

    -- Khóa advisory theo transaction idempotency key chống race condition song song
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

    -- Xác định building sở hữu tài khoản ngân hàng & đối chiếu SHA-256 hằng thời gian trên sepay_api_key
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

    -- Fallback nếu payload không gửi accountNumber: đối chiếu theo sepay_api_key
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

    -- Chỉ tìm hóa đơn trong chính tòa nhà đã xác thực (cách ly đa tenant tuyệt đối)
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

    -- Re-check idempotency sau khi khóa hàng
    IF EXISTS (
        SELECT 1 FROM public.payment_transactions
        WHERE idempotency_key = v_sepay_id
          AND status IN ('SUCCESS', 'PARTIAL_PAID', 'OVERPAID', 'UNMATCHED')
    ) THEN
        RETURN jsonb_build_object('success', true, 'status', 'DUPLICATE', 'message', 'Giao dịch SePay này đã được ghi nhận trước đó.');
    END IF;

    IF NOT FOUND THEN
        SELECT id INTO v_user_id FROM public.users WHERE role IN ('admin', 'management') LIMIT 1;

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
        SELECT id INTO v_user_id FROM public.users WHERE role IN ('admin', 'management') LIMIT 1;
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
        SELECT id INTO v_user_id FROM public.users WHERE role IN ('admin', 'management') LIMIT 1;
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
        SELECT id INTO v_user_id FROM public.users WHERE role IN ('admin', 'management') LIMIT 1;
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

-- ============================================================================
-- PART 5: FIX SCALABILITY RPCS & RESTORE REALTIME TABLES
-- ============================================================================

CREATE OR REPLACE FUNCTION public.fn_generate_invoice_payment_code()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_period_digits TEXT;
    v_clean_period TEXT := TRIM(COALESCE(NEW.period, ''));
BEGIN
    IF NEW.payment_code IS NULL OR NEW.payment_code = '' THEN
        IF v_clean_period ~ '^(0[1-9]|1[0-2])/\d{4}$' THEN
            v_period_digits := right(split_part(v_clean_period, '/', 2), 2) || split_part(v_clean_period, '/', 1);
        ELSIF v_clean_period ~ '^\d{4}-(0[1-9]|1[0-2])$' THEN
            v_period_digits := right(split_part(v_clean_period, '-', 1), 2) || split_part(v_clean_period, '-', 2);
        ELSE
            v_period_digits := to_char(CURRENT_DATE, 'YYMM');
        END IF;
        NEW.payment_code := 'INV' || v_period_digits || upper(substring(replace(NEW.id::text, '-', ''), 1, 8));
    END IF;
    RETURN NEW;
END;
$function$;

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
    v_effective_actor_id UUID;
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

    v_effective_actor_id := v_calling_user_id;
    IF v_effective_actor_id IS NULL THEN
        SELECT bm.user_id INTO v_effective_actor_id
        FROM public.building_memberships bm
        JOIN public.users u ON u.id = bm.user_id
        WHERE bm.building_id = p_building_id
          AND bm.is_active = true
          AND u.is_active = true
          AND u.is_locked = false
        ORDER BY bm.created_at ASC
        LIMIT 1;
    END IF;
    IF v_effective_actor_id IS NULL THEN
        SELECT id INTO v_effective_actor_id
        FROM public.users
        WHERE role IN ('admin', 'management')
          AND is_active = true
          AND is_locked = false
        ORDER BY created_at ASC
        LIMIT 1;
    END IF;
    IF v_effective_actor_id IS NULL THEN
        RAISE EXCEPTION 'Không xác định được người thực hiện hợp lệ cho submitted_by.' USING ERRCODE = '22023';
    END IF;

    WITH safe_array AS (
        SELECT CASE
            WHEN jsonb_typeof(p_readings) = 'array' THEN p_readings
            ELSE '[]'::jsonb
        END AS arr
    ),
    raw_items AS (
        SELECT DISTINCT ON (UPPER(TRIM(elem->>'apartment_code')))
            UPPER(TRIM(elem->>'apartment_code')) AS apt_code,
            COALESCE(NULLIF(TRIM(elem->>'electric_reading'), '')::numeric, 0.0) AS elec_reading,
            COALESCE(NULLIF(TRIM(elem->>'water_reading'), '')::numeric, 0.0) AS water_reading,
            ord
        FROM safe_array,
             jsonb_array_elements(safe_array.arr) WITH ORDINALITY AS t(elem, ord)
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
            reviewed_by = v_effective_actor_id,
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
            v_effective_actor_id,
            v_effective_actor_id,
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
        COALESCE(jsonb_agg(apt_code ORDER BY ord), '[]'::jsonb)
    INTO v_success_count, v_imported_codes
    FROM all_done;

    RETURN jsonb_build_object(
        'success', TRUE,
        'imported_count', v_success_count,
        'imported_codes', v_imported_codes,
        'message', 'Đã nhập thành công ' || v_success_count || ' chỉ số điện nước vào hệ thống.'
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.generate_resident_activation_codes(
    p_building_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_catalog'
AS $function$
DECLARE
    v_is_service BOOLEAN := COALESCE(auth.jwt() ->> 'role', '') = 'service_role';
    v_calling_user_id UUID := auth.uid();
    v_staff_buildings UUID[];
    v_record RECORD;
    v_code TEXT;
    v_code_hash TEXT;
    v_count INT := 0;
BEGIN
    IF NOT v_is_service THEN
        IF p_building_id IS NOT NULL THEN
            IF NOT public.is_building_staff(p_building_id, ARRAY['admin', 'management', 'manager', 'owner', 'staff', 'receptionist']) THEN
                RAISE EXCEPTION 'Truy cập bị từ chối: Bạn không có quyền tạo mã kích hoạt cho tòa nhà này.' USING ERRCODE = '42501';
            END IF;
        ELSIF NOT public.is_super_admin() THEN
            RAISE EXCEPTION 'Truy cập bị từ chối: Vui lòng chỉ định tòa nhà hợp lệ.' USING ERRCODE = '42501';
        END IF;

        SELECT array_agg(b_id) INTO v_staff_buildings
        FROM public.get_user_accessible_staff_buildings(
            ARRAY['admin', 'management', 'manager', 'owner', 'staff', 'receptionist']
        ) AS b_id;
    END IF;

    FOR v_record IN
        SELECT ra.user_id, ra.apartment_id, u.phone
        FROM public.residents_apartments ra
        JOIN public.users u ON u.id = ra.user_id
        JOIN public.apartments a ON a.id = ra.apartment_id
        WHERE (p_building_id IS NULL OR a.building_id = p_building_id)
          AND (v_is_service OR public.is_super_admin() OR a.building_id = ANY(COALESCE(v_staff_buildings, ARRAY[]::UUID[])))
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
    v_staff_buildings UUID[];
    v_invoices_created INT := 0;
    v_skipped_count INT := 0;
    v_total_amount NUMERIC := 0;
    v_items_created INT := 0;
BEGIN
    IF NOT v_is_service THEN
        IF auth.uid() IS NULL THEN
            RAISE EXCEPTION 'Yêu cầu đăng nhập để phát hành hóa đơn hàng loạt.' USING ERRCODE = '42501';
        END IF;

        SELECT array_agg(b_id) INTO v_staff_buildings
        FROM public.get_user_accessible_staff_buildings(
            ARRAY['admin', 'management', 'manager', 'owner', 'accountant']
        ) AS b_id;

        IF NOT v_is_super AND (v_staff_buildings IS NULL OR cardinality(v_staff_buildings) = 0) THEN
            RAISE EXCEPTION 'Không có quyền phát hành hóa đơn hàng loạt.' USING ERRCODE = '42501';
        END IF;
    END IF;

    -- Khóa căn hộ mục tiêu chống phát hành trùng hóa đơn khi 2 kế toán bấm cùng lúc
    PERFORM 1
    FROM public.apartments a
    WHERE a.is_empty = false
      AND (v_is_service OR v_is_super OR a.building_id = ANY(COALESCE(v_staff_buildings, ARRAY[]::UUID[])))
      AND (p_target_apartment_ids IS NULL OR a.id = ANY(p_target_apartment_ids))
    FOR UPDATE OF a;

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
              OR a.building_id = ANY(COALESCE(v_staff_buildings, ARRAY[]::UUID[]))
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
            apartment_id, period, due_date, total_amount, status, created_at, updated_at
        )
        SELECT
            c.apartment_id, p_period, p_due_date::date, c.apt_total, 'unpaid'::public.invoice_status, now(), now()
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
        (SELECT COUNT(*)::INT FROM inserted_items)
    INTO v_invoices_created, v_skipped_count, v_total_amount, v_items_created;

    RETURN jsonb_build_object(
        'success', true,
        'period', p_period,
        'invoices_created', v_invoices_created,
        'items_created', v_items_created,
        'skipped_count', v_skipped_count,
        'total_amount', v_total_amount,
        'message', 'Đã phát hành ' || v_invoices_created || ' hóa đơn thành công'
    );
END;
$function$;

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
    WHERE id = p_announcement_id
    FOR UPDATE;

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
            id, building_id, user_id, apartment_id, title, body, type, payload, is_read, created_at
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
    WHERE id = p_announcement_id;

    RETURN jsonb_build_object(
        'success', TRUE,
        'sent_count', v_count,
        'total_recipients', v_total_recipients,
        'message', 'Đã gửi thông báo đến ' || v_count || ' cư dân mới (Tổng: ' || v_total_recipients || ' người nhận).'
    );
END;
$function$;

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
        ELSE
            IF v_is_super THEN
                v_target_buildings := NULL;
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
                    v_can_view_finance := false;
                ELSE
                    v_target_buildings := v_allowed_buildings;
                    v_can_view_finance := EXISTS (
                        SELECT 1
                        FROM public.get_user_accessible_staff_buildings(
                            ARRAY['admin', 'management', 'manager', 'owner', 'accountant']
                        ) AS fb(id)
                    );
                END IF;
            END IF;
        END IF;
    ELSE
        v_can_view_finance := true;
        IF p_building_id IS NOT NULL THEN
            v_target_buildings := ARRAY[p_building_id];
        ELSE
            v_target_buildings := NULL;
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
          AND (v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings));

        SELECT EXISTS (
            SELECT 1
            FROM public.invoices i
            JOIN public.apartments a ON a.id = i.apartment_id
            WHERE i.period IN (v_current_period, v_current_period_alt)
              AND i.status::text <> 'cancelled'
              AND (v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings))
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
              AND (v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings))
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

        -- Thống kê kỳ mục tiêu (tách bạch unpaid_count và overdue_count để không đếm trùng)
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
          AND (v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings));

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
              AND (v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings))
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

REVOKE ALL ON FUNCTION public.get_building_dashboard_kpis(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_building_dashboard_kpis(uuid) TO authenticated, service_role;

-- Khôi phục 3 bảng vẫn đang được Flutter Realtime theo dõi trực tiếp
DO $$
DECLARE
    v_tbl TEXT;
BEGIN
    FOREACH v_tbl IN ARRAY ARRAY['meter_reading_submissions', 'emergency_contacts', 'building_rules'] LOOP
        IF to_regclass('public.' || v_tbl) IS NOT NULL
           AND NOT EXISTS (
               SELECT 1
               FROM pg_publication_tables
               WHERE pubname = 'supabase_realtime'
                 AND schemaname = 'public'
                 AND tablename = v_tbl
           )
        THEN
            EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', v_tbl);
        END IF;
    END LOOP;
END $$;

COMMIT;
