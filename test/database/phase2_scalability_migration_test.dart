import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Migration 52 - Phase 2 Scalability, Sequences, Indexes & InitPlan RLS', () {
    late String migrationSql;
    late String executableSql;

    setUpAll(() {
      final file = File(
        'supabase/migrations/20261201010000_scalability_sequences_indexes_rls_and_set_based_rpcs.sql',
      );
      expect(file.existsSync(), isTrue, reason: 'Migration #52 file must exist');
      migrationSql = file.readAsStringSync();
      executableSql = migrationSql
          .split('\n')
          .where((line) => !line.trimLeft().startsWith('--'))
          .join('\n');
    });

    test('contains zero emojis in migration SQL', () {
      final emojiRegex = RegExp(
        r'[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}]',
        unicode: true,
      );
      expect(emojiRegex.hasMatch(migrationSql), isFalse);
    });

    test('replaces MAX(SUBSTRING)/COUNT(*)+1 generators with atomic sequences', () {
      for (final seq in [
        'apartment_ledger_entry_code_seq',
        'credit_note_code_seq',
        'parcel_code_seq',
        'visitor_pass_code_seq',
        'invoice_receipt_number_seq',
      ]) {
        expect(
          executableSql,
          contains('CREATE SEQUENCE IF NOT EXISTS public.$seq'),
        );
        expect(executableSql, contains("nextval('public.$seq')"));
      }

      expect(executableSql, isNot(contains('MAX(SUBSTRING')));
      expect(executableSql, isNot(contains('COUNT(*), 0) + 1')));
      expect(executableSql, contains('extensions.digest('));
      expect(executableSql, contains('extensions.gen_random_bytes('));
      expect(
        executableSql,
        contains("replace(NEW.id::text, '-', ''), 1, 8"),
      );
    });

    test('creates strategic indexes and trims redundant indexes', () {
      expect(
        executableSql,
        contains('idx_notifications_announcement_id_read'),
      );
      expect(
        executableSql,
        contains("payload->>'announcement_id'"),
      );
      expect(
        executableSql,
        contains('idx_payment_transactions_idempotency_key'),
      );
      expect(
        executableSql,
        contains('idx_notifications_user_read_created'),
      );
      expect(
        executableSql,
        contains('DROP INDEX IF EXISTS public.idx_invoices_apt_period'),
      );
      expect(
        executableSql,
        contains('DROP INDEX IF EXISTS public.idx_vehicles_apartment_id'),
      );
    });

    test('fixes broken organization policies and converts policies to InitPlan', () {
      expect(
        executableSql,
        contains('public.get_user_accessible_staff_buildings('),
      );
      expect(
        executableSql,
        contains('public.get_user_accessible_apartments()'),
      );
      expect(
        executableSql,
        contains('public.get_user_accessible_tenant_buildings()'),
      );
      expect(
        executableSql,
        contains('om.organization_id = buildings.organization_id'),
      );
      expect(
        executableSql,
        contains('om.organization_id = organizations.id'),
      );
      expect(
        executableSql,
        isNot(contains('om.organization_id = om.organization_id')),
      );
      expect(executableSql, isNot(contains('om.organization_id = om.id')));
      expect(
        executableSql,
        contains('DROP POLICY IF EXISTS "Chỉ Admin mới xem được role_change_log"'),
      );

      // Verify every auth.uid() occurrence inside CREATE POLICY clauses is wrapped in SELECT
      final policyRegex = RegExp(
        r'CREATE POLICY\b[\s\S]*?;',
        multiLine: true,
      );
      final bareAuthUidRegex = RegExp(r'\bauth\.uid\(\)');
      for (final match in policyRegex.allMatches(executableSql)) {
        final statement = match.group(0)!;
        final stripped = statement.replaceAll(
          RegExp(r'\(\s*SELECT\s+auth\.uid\(\)\s*\)', caseSensitive: false),
          '',
        );
        expect(
          bareAuthUidRegex.hasMatch(stripped),
          isFalse,
          reason: 'Policy uses bare auth.uid() without InitPlan SELECT: $statement',
        );
      }
    });

    test('eliminates nonexistent public.user_buildings and uses set-based RPCs', () {
      expect(executableSql, isNot(contains('user_buildings')));
      for (final fn in [
        'broadcast_announcement',
        'mark_announcement_read',
        'validate_monthly_bulk_invoices',
        'generate_valid_bulk_invoices',
        'batch_import_meter_readings',
        'send_invoice_dunning_notifications',
      ]) {
        expect(
          executableSql,
          contains('CREATE OR REPLACE FUNCTION public.$fn('),
        );
      }
    });

    test('trims 8 unused tables from supabase_realtime publication', () {
      for (final tbl in [
        '_applied_migrations',
        'amenity_bookings',
        'amenity_maintenance_windows',
        'building_rules',
        'emergency_contacts',
        'invoice_items',
        'issue_images',
        'meter_reading_submissions',
      ]) {
        expect(executableSql, contains("'$tbl'"));
      }
      expect(
        executableSql,
        contains('ALTER PUBLICATION supabase_realtime DROP TABLE public.%I'),
      );
    });
  });
}
