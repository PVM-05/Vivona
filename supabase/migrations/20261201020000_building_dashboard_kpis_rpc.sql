-- =============================================================================
-- Migration #53: Building Dashboard KPIs RPC & Drop public.users from Realtime
-- =============================================================================
-- Mục tiêu (Phase 3 - Performance & Scalability):
--   1. Tạo RPC public.get_building_dashboard_kpis(p_building_id uuid DEFAULT NULL)
--      để tổng hợp toàn bộ chỉ số Dashboard (căn hộ, cư dân, phản ánh, liên kết,
--      xe, chỉ số điện nước, thống kê tài chính kỳ hiện tại & xu hướng 6 tháng)
--      trực tiếp trên PostgreSQL -> loại bỏ việc tải toàn bộ bảng về client.
--   2. Giới hạn quyền thực thi RPC chỉ cho `authenticated` và `service_role`
--      (kèm kiểm tra RBAC đa tầng `is_super_admin()` / `get_user_accessible_staff_buildings()`).
--   3. Gỡ bỏ bảng `public.users` khỏi publication `supabase_realtime` (idempotent)
--      để giảm tải WAL CDC replication slot (từ 13 bảng xuống còn 12 bảng).
-- =============================================================================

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
    v_allowed_buildings uuid[];
    v_target_buildings uuid[];
    v_vn_now timestamp;
    v_current_period text;
    v_target_period text;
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
    -- 1. Kiểm tra xác thực & phân quyền đa tòa nhà
    IF NOT v_is_service_role THEN
        IF v_uid IS NULL THEN
            RAISE EXCEPTION 'Yêu cầu đăng nhập để truy cập KPI tòa nhà'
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
        ELSE
            IF v_is_super THEN
                v_target_buildings := NULL;
            ELSE
                SELECT ARRAY(
                    SELECT b.id
                    FROM public.get_user_accessible_staff_buildings() AS b(id)
                )
                INTO v_allowed_buildings;

                IF v_allowed_buildings IS NULL OR cardinality(v_allowed_buildings) = 0 THEN
                    -- Chặn tài khoản cư dân không có quyền BQL gọi RPC tổng hợp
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
                ELSE
                    v_target_buildings := v_allowed_buildings;
                END IF;
            END IF;
        END IF;
    ELSE
        IF p_building_id IS NOT NULL THEN
            v_target_buildings := ARRAY[p_building_id];
        ELSE
            v_target_buildings := NULL;
        END IF;
    END IF;

    -- 2. Xác định kỳ tài chính theo múi giờ Việt Nam (Asia/Ho_Chi_Minh)
    v_vn_now := timezone('Asia/Ho_Chi_Minh', now());
    v_current_period := to_char(v_vn_now, 'MM/YYYY');

    -- Trường hợp nhân sự BQL chưa được gán tòa nhà nào -> trả về bộ KPI bằng 0 an toàn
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

    -- 3. Tổng hợp căn hộ & cư dân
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

    -- 4. Tổng hợp phản ánh, yêu cầu liên kết, chỉ số điện nước, phương tiện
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
    INTO v_pending_confirmation_invoices_count
    FROM public.invoices i
    JOIN public.apartments a ON a.id = i.apartment_id
    WHERE i.status::text IN ('pending_confirmation', 'under_review')
      AND (v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings));

    SELECT
        COUNT(*) FILTER (WHERE m.status = 'pending')::integer,
        COUNT(*) FILTER (WHERE m.status = 'pending' AND COALESCE(m.is_anomaly, false) = true)::integer
    INTO v_pending_meter_readings_count, v_pending_anomaly_readings_count
    FROM public.meter_reading_submissions m
    JOIN public.apartments a ON a.id = m.apartment_id
    WHERE v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings);

    SELECT COUNT(*)::integer
    INTO v_pending_vehicles_count
    FROM public.vehicles v
    JOIN public.apartments a ON a.id = v.apartment_id
    WHERE v.status = 'pending'
      AND (v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings));

    -- 5. Xác định kỳ tài chính hiển thị (ưu tiên kỳ hiện tại; fallback về kỳ mới nhất nếu kỳ hiện tại chưa phát hành hóa đơn)
    SELECT EXISTS (
        SELECT 1
        FROM public.invoices i
        JOIN public.apartments a ON a.id = i.apartment_id
        WHERE i.period = v_current_period
          AND i.status::text <> 'cancelled'
          AND (v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings))
    )
    INTO v_has_current_invoices;

    IF v_has_current_invoices THEN
        v_target_period := v_current_period;
    ELSE
        SELECT i.period
        INTO v_target_period
        FROM public.invoices i
        JOIN public.apartments a ON a.id = i.apartment_id
        WHERE i.status::text <> 'cancelled'
          AND (v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings))
        ORDER BY
            CASE
                WHEN i.period ~ '^\d{2}/\d{4}$' THEN
                    make_date(split_part(i.period, '/', 2)::integer, split_part(i.period, '/', 1)::integer, 1)
                WHEN i.period ~ '^\d{4}-\d{2}$' THEN
                    make_date(split_part(i.period, '-', 1)::integer, split_part(i.period, '-', 2)::integer, 1)
                ELSE date_trunc('month', i.created_at)::date
            END DESC,
            i.created_at DESC
        LIMIT 1;

        v_target_period := COALESCE(v_target_period, v_current_period);
    END IF;

    -- 6. Thống kê tài chính kỳ mục tiêu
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
        'unpaid_count', COUNT(*) FILTER (WHERE i.status::text IN ('unpaid', 'pending')),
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
    WHERE i.period = v_target_period
      AND i.status::text <> 'cancelled'
      AND (v_target_buildings IS NULL OR a.building_id = ANY(v_target_buildings));

    -- 7. Xu hướng doanh thu 6 tháng gần nhất (theo múi giờ VN)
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
                WHEN i.period ~ '^\d{4}-\d{2}$' THEN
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

REVOKE ALL ON FUNCTION public.get_building_dashboard_kpis(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_building_dashboard_kpis(uuid) FROM anon;
GRANT EXECUTE ON FUNCTION public.get_building_dashboard_kpis(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_building_dashboard_kpis(uuid) TO service_role;

-- Gỡ bảng public.users khỏi supabase_realtime publication (idempotent)
DO $$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM pg_publication_tables
        WHERE pubname = 'supabase_realtime'
          AND schemaname = 'public'
          AND tablename = 'users'
    ) THEN
        ALTER PUBLICATION supabase_realtime DROP TABLE public.users;
    END IF;
END;
$$;
