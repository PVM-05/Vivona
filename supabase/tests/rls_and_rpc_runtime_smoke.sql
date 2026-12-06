-- ============================================================================
-- Vivona — SQL / RLS / RPC Runtime Smoke Suite (Chạy trên Staging trong ROLLBACK)
-- ============================================================================
-- Mục đích: Phát hiện sớm lỗi thiếu RLS, policy mở toang, overload hàm,
-- sai tên cột PL/pgSQL (như 42703 trên role_delegations) và lỗ hổng quyền anon.
-- Toàn bộ khối chạy trong BEGIN ... ROLLBACK nên an toàn, không làm bẩn dữ liệu.
-- ============================================================================

BEGIN;

-- 1. Cổng Catalog & Bảo mật Cấu trúc
DO $$
DECLARE
    v_missing_rls INT;
    v_open_true INT;
    v_missing_search_path INT;
    v_overloaded INT;
    v_bad_rd INT;
    v_public_sensitive_buckets INT;
    v_legacy_storage_policies INT;
BEGIN
    SELECT count(*) INTO v_missing_rls
    FROM pg_tables
    WHERE schemaname = 'public' AND NOT rowsecurity;
    IF v_missing_rls > 0 THEN
        RAISE EXCEPTION 'FAIL: Phát hiện % bảng trong public chưa bật RLS', v_missing_rls;
    END IF;

    SELECT count(*) INTO v_open_true
    FROM pg_policies
    WHERE schemaname = 'public'
      AND (qual IN ('true', '(true)') OR with_check IN ('true', '(true)'))
      AND NOT (tablename = 'subscription_plans' AND policyname = 'subscription_plans_read_all');
    IF v_open_true > 0 THEN
        RAISE EXCEPTION 'FAIL: Phát hiện % policy USING(true)/WITH CHECK(true) trái phép', v_open_true;
    END IF;

    SELECT count(*) INTO v_missing_search_path
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.prosecdef = true
      AND (p.proconfig IS NULL OR NOT EXISTS (
          SELECT 1 FROM unnest(p.proconfig) cfg WHERE cfg LIKE 'search_path=%'
      ));
    IF v_missing_search_path > 0 THEN
        RAISE EXCEPTION 'FAIL: Phát hiện % hàm SECURITY DEFINER thiếu search_path', v_missing_search_path;
    END IF;

    SELECT count(*) INTO v_overloaded
    FROM (
        SELECT p.proname
        FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public'
        GROUP BY p.proname
        HAVING count(*) > 1
    ) ov;
    IF v_overloaded > 0 THEN
        RAISE EXCEPTION 'FAIL: Phát hiện % hàm bị overload trong public', v_overloaded;
    END IF;

    SELECT count(*) INTO v_bad_rd
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND (p.prosrc ILIKE '%delegate_user_id%' OR p.prosrc ILIKE '%rd.is_active%');
    IF v_bad_rd > 0 THEN
        RAISE EXCEPTION 'FAIL: Phát hiện % hàm tham chiếu sai cột role_delegations', v_bad_rd;
    END IF;

    SELECT count(*) INTO v_public_sensitive_buckets
    FROM storage.buckets
    WHERE id IN ('issue-images', 'meter-readings', 'handover-docs', 'vehicle-docs')
      AND (public = true OR file_size_limit IS NULL OR allowed_mime_types IS NULL);
    IF v_public_sensitive_buckets > 0 THEN
        RAISE EXCEPTION 'FAIL: Có % bucket nhạy cảm chưa khóa private hoặc thiếu MIME/size limit', v_public_sensitive_buckets;
    END IF;

    SELECT count(*) INTO v_legacy_storage_policies
    FROM pg_policies
    WHERE schemaname = 'storage'
      AND tablename = 'objects'
      AND policyname IN (
          'Public Read issue-images',
          'Authenticated Read Access',
          'Authenticated Insert issue-images',
          'Public Read meter-readings',
          'Authenticated Insert meter-readings',
          'Authenticated Insert avatars',
          'handover_docs_insert_policy'
      );
    IF v_legacy_storage_policies > 0 THEN
        RAISE EXCEPTION 'FAIL: Còn sót % policy Storage cũ quá rộng', v_legacy_storage_policies;
    END IF;

    IF has_function_privilege('anon', 'public.complete_resident_activation(text,text,text,uuid,text)', 'EXECUTE') THEN
        RAISE EXCEPTION 'FAIL: anon không được phép EXECUTE complete_resident_activation';
    END IF;
    IF has_function_privilege('anon', 'public.get_building_dashboard_kpis(uuid)', 'EXECUTE') THEN
        RAISE EXCEPTION 'FAIL: anon không được phép EXECUTE get_building_dashboard_kpis';
    END IF;
    IF has_function_privilege('anon', 'public.process_sepay_webhook(jsonb,text)', 'EXECUTE') THEN
        RAISE EXCEPTION 'FAIL: anon không được phép EXECUTE process_sepay_webhook';
    END IF;
    IF has_function_privilege('anon', 'public.process_bank_payment_webhook(jsonb)', 'EXECUTE') THEN
        RAISE EXCEPTION 'FAIL: anon không được phép EXECUTE process_bank_payment_webhook';
    END IF;
END $$;

-- 2. Cổng Thực Thi Thật Dưới Vai Trò authenticated (AAL2)
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000099', true);
SELECT set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-000000000099","role":"authenticated","aal":"aal2"}', true);

DO $$
DECLARE
    v_cnt INT;
    v_has_role BOOLEAN;
BEGIN
    SELECT count(*) INTO v_cnt FROM public.get_user_accessible_buildings();
    SELECT public.has_building_role('00000000-0000-0000-0000-000000000002'::uuid, ARRAY['admin']) INTO v_has_role;
    SELECT count(*) INTO v_cnt FROM public.get_user_accessible_organizations();
    SELECT count(*) INTO v_cnt FROM public.get_user_accessible_apartments();
    SELECT count(*) INTO v_cnt FROM public.get_user_accessible_tenant_buildings();
END $$;

-- 3. Cổng Thực Thi Thật Dưới Vai Trò anon (Chặn leo thang & giữ lookup công khai)
RESET ROLE;
SET LOCAL ROLE anon;
SELECT set_config('request.jwt.claims', '{"role":"anon"}', true);

DO $$
DECLARE
    v_lookup JSONB;
    v_blocked BOOLEAN := false;
BEGIN
    SELECT public.verify_document_lookup('INVALID-SMOKE-CODE') INTO v_lookup;

    BEGIN
        PERFORM public.get_building_dashboard_kpis(NULL);
    EXCEPTION
        WHEN insufficient_privilege THEN
            v_blocked := true;
    END;

    IF NOT v_blocked THEN
        RAISE EXCEPTION 'FAIL: anon gọi get_building_dashboard_kpis(NULL) không bị chặn';
    END IF;
END $$;

ROLLBACK;
