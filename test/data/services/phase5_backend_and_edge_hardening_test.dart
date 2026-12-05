import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Phase 5A Backend Migration #54 & Edge Functions Hardening', () {
    test('Migration #54 vá schema drift, unique idempotency_key, locks & RLS', () {
      final sql = File(
        'supabase/migrations/20261201030000_phase5_cross_review_hardening.sql',
      ).readAsStringSync();

      expect(sql, contains('uq_payment_transactions_idempotency_key'));
      expect(sql, contains('uq_building_payment_configs_active_tmn'));
      expect(sql, contains('pg_advisory_xact_lock'));
      expect(sql, contains('WHEN unique_violation THEN'));
      expect(sql, contains('DROP POLICY IF EXISTS "maintenance_funds_update_tenant"'));
      expect(sql, contains('vehicles_resident_insert'));
      expect(sql, contains('get_user_accessible_staff_buildings'));
      expect(sql, contains('is_aal2_if_mfa_enrolled()'));
      expect(sql, contains('ALTER PUBLICATION supabase_realtime ADD TABLE'));
      expect(sql, contains('meter_reading_submissions'));
      expect(sql, contains('emergency_contacts'));
      expect(sql, contains('building_rules'));
    });

    test('create-vnpay-url chuẩn hóa + thay %20, đúng URL production và kiểm tra RBAC trước secret', () {
      final ts = File('supabase/functions/create-vnpay-url/index.ts').readAsStringSync();

      expect(ts, contains('.replace(/%20/g, "+")'));
      expect(ts, contains('https://pay.vnpayment.vn/vpcpay.html'));
      expect(ts, isNot(contains('Deno.env.get("VNPAY_HASH_SECRET")')));
      expect(ts, contains('is_active !== true || userRes.data.is_locked === true'));
      expect(ts, contains('paidTxnsRes.error'));
    });

    test('vnpay-ipn chuẩn hóa + thay %20, lọc is_active=true và xử lý vnp_TransactionNo="0"', () {
      final ts = File('supabase/functions/vnpay-ipn/index.ts').readAsStringSync();

      expect(ts, contains('.replace(/%20/g, "+")'));
      expect(ts, contains('.eq("is_active", true)'));
      expect(ts, contains('rawTxNo !== "0"'));
      expect(ts, contains('Number.isFinite(amount)'));
    });

    test('sepay-webhook bỏ query api_key và trả 503 khi timeout/lỗi DB tạm thời', () {
      final ts = File('supabase/functions/sepay-webhook/index.ts').readAsStringSync();

      expect(ts, isNot(contains('searchParams.get("api_key")')));
      expect(ts, contains('status: 503'));
      expect(ts, contains('57014'));
    });

    test('send-fcm-notification bắt buộc xác thực webhook, claim pushed_at và chỉ xóa UNREGISTERED', () {
      final ts = File('supabase/functions/send-fcm-notification/index.ts').readAsStringSync();

      expect(ts, contains('constantTimeDigestEqual'));
      expect(ts, contains('if (!isServiceRole && !isSecretMatch)'));
      expect(ts, contains('pushed_at'));
      expect(ts, contains('errorCode === "UNREGISTERED"'));
      expect(ts, contains('result.status === 401'));
      expect(ts, contains('releaseClaim'));
      expect(ts, contains('pushed_at: null'));
      expect(
        ts.indexOf('if (!isServiceRole && !isSecretMatch)'),
        lessThan(ts.indexOf('await req.json()')),
      );
    });

    test('Migration #55 sửa role_delegations, payment_transactions RLS, paid_amount, v_finance_buildings & Storage private', () {
      final sql = File(
        'supabase/migrations/20261205010000_phase6a_live_rls_storage_and_payment_fixes.sql',
      ).readAsStringSync();

      expect(sql, isNot(contains('delegate_user_id')));
      expect(sql, isNot(contains('rd.is_active')));
      expect(sql, contains('rd.delegate_id'));
      expect(sql, contains('COALESCE(rd.is_revoked, false) = false'));
      expect(sql, contains('rd.ends_at > now()'));
      expect(sql, contains('payment_transactions_read'));
      expect(sql, contains('v_tx.building_id IS DISTINCT FROM v_inv.invoice_building_id'));
      expect(sql, contains('paid_amount = v_cumulative_paid'));
      expect(sql, contains('v_finance_buildings'));
      expect(sql, contains("SET public = false"));
    });
  });
}
