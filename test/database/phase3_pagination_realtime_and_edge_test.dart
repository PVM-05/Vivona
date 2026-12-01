import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vivona/data/models/apartment_model.dart';
import 'package:vivona/data/models/resident_model.dart';
import 'package:vivona/data/providers/dashboard_providers.dart';
import 'package:vivona/data/providers/management_provider.dart';
import 'package:vivona/data/repositories/accounting_repository.dart';

void main() {
  group('Phase 3 - Pagination, Server KPIs, Realtime & Edge Caching', () {
    test('Migration #53 định nghĩa RPC get_building_dashboard_kpis an toàn & gỡ public.users khỏi Realtime', () {
      final migrationSql = File(
        'supabase/migrations/20261201020000_building_dashboard_kpis_rpc.sql',
      ).readAsStringSync();

      expect(migrationSql, contains('CREATE OR REPLACE FUNCTION public.get_building_dashboard_kpis'));
      expect(migrationSql, contains('public.is_super_admin()'));
      expect(migrationSql, contains('public.get_user_accessible_staff_buildings()'));
      expect(migrationSql, contains("REVOKE ALL ON FUNCTION public.get_building_dashboard_kpis(uuid) FROM PUBLIC"));
      expect(migrationSql, contains("REVOKE ALL ON FUNCTION public.get_building_dashboard_kpis(uuid) FROM anon"));
      expect(migrationSql, contains("GRANT EXECUTE ON FUNCTION public.get_building_dashboard_kpis(uuid) TO authenticated"));
      expect(migrationSql, contains("ALTER PUBLICATION supabase_realtime DROP TABLE public.users"));
    });

    test('BuildingDashboardKpis.fromJson parse chính xác KPI tài chính và xu hướng 6 tháng', () {
      final kpis = BuildingDashboardKpis.fromJson({
        'building_id': 'bld-1',
        'current_period': '12/2026',
        'total_apartments': 120,
        'empty_apartments': 10,
        'occupied_apartments': 110,
        'total_residents': 315,
        'pending_issues_count': 4,
        'in_progress_issues_count': 2,
        'pending_link_requests_count': 3,
        'pending_confirmation_invoices_count': 5,
        'pending_meter_readings_count': 7,
        'pending_anomaly_readings_count': 1,
        'pending_vehicles_count': 6,
        'financial_stats': {
          'period': '12/2026',
          'total_expected': 250000000,
          'total_collected': 180000000,
          'total_unpaid': 70000000,
          'paid_count': 80,
          'unpaid_count': 25,
          'overdue_count': 5,
          'pending_confirmation_count': 5,
        },
        'revenue_trend': [
          {'period': '11/2026', 'collected': 160000000, 'unpaid': 20000000},
          {'period': '12/2026', 'collected': 180000000, 'unpaid': 70000000},
        ],
      });

      expect(kpis.buildingId, 'bld-1');
      expect(kpis.totalApartments, 120);
      expect(kpis.totalResidents, 315);
      expect(kpis.pendingIssuesCount, 4);
      expect(kpis.pendingConfirmationInvoicesCount, 5);
      expect(kpis.pendingMeterReadingsCount, 7);
      expect(kpis.pendingAnomalyReadingsCount, 1);
      expect(kpis.pendingVehiclesCount, 6);

      final stats = kpis.toFinancialStats();
      expect(stats.paidTotal, 180000000.0);
      expect(stats.unpaidTotal, 70000000.0);
      expect(stats.paidCount, 80);
      expect(stats.unpaidCount, 30);
      expect(stats.pendingConfirmationCount, 5);

      expect(kpis.revenueTrend.length, 2);
      expect(kpis.revenueTrend.first.shortLabel, 'T11');
      expect(kpis.revenueTrend.last.shortLabel, 'T12');
      expect(kpis.revenueTrend.last.paidAmount, 180000000.0);
    });

    test('calculateAgingReportFallback cô lập nghiêm ngặt hóa đơn theo filterBuildingId', () {
      final repo = AccountingRepository();
      final invoices = [
        {
          'id': 'inv-b1',
          'apartment_id': 'apt-1',
          'apartment_code': 'A0101',
          'apartments': {'code': 'A0101', 'building_id': 'bld-1'},
          'total_amount': 1200000.0,
          'status': 'unpaid',
          'period': '12/2026',
          'due_date': DateTime.now().subtract(const Duration(days: 5)).toIso8601String(),
        },
        {
          'id': 'inv-b2',
          'apartment_id': 'apt-2',
          'apartment_code': 'B0202',
          'apartments': {'code': 'B0202', 'building_id': 'bld-2'},
          'total_amount': 9000000.0,
          'status': 'overdue',
          'period': '12/2026',
          'due_date': DateTime.now().subtract(const Duration(days: 40)).toIso8601String(),
        },
      ];

      final report = repo.calculateAgingReportFallback(
        invoices: invoices,
        filterBuildingId: 'bld-1',
        filterPeriod: '12/2026',
      );

      expect(report.summary.totalInvoiceCount, 1);
      expect(report.summary.totalOutstanding, 1200000.0);
      expect(report.debtors.map((d) => d.apartmentCode), ['A0101']);
    });

    test('filterResidentsForBuilding chặn rò rỉ tài khoản cư dân chưa gắn căn hộ sang tòa nhà khác', () {
      final b1Apt = ApartmentModel(
        id: 'apt-b1',
        code: 'A0101',
        buildingCode: 'A',
        floorNumber: 1,
        buildingId: 'bld-1',
      );

      final linkedResident = ResidentModel(
        id: 'res-linked',
        fullName: 'Cư dân A0101',
        role: 'resident',
        apartments: [
          ResidentApartmentLink(
            apartmentId: 'apt-b1',
            apartmentCode: 'A0101',
            relationRole: 'owner',
            apartment: b1Apt,
          ),
        ],
      );

      final unlinkedResident = ResidentModel(
        id: 'res-unlinked',
        fullName: 'Tài khoản chưa liên kết',
        role: 'resident',
        apartments: const [],
      );

      final filteredB1 = filterResidentsForBuilding(
        residents: [linkedResident, unlinkedResident],
        buildingApartments: [b1Apt],
        activeBuildingId: 'bld-1',
      );
      expect(filteredB1.map((r) => r.id), ['res-linked']);

      final filteredEmptyB2 = filterResidentsForBuilding(
        residents: [linkedResident, unlinkedResident],
        buildingApartments: const [],
        activeBuildingId: 'bld-2',
      );
      expect(filteredEmptyB2, isEmpty);
    });

    test('4 Edge Functions có cache module-level, timeout và Promise.all nhưng giữ nguyên contract bảo mật', () {
      final fcmSrc = File('supabase/functions/send-fcm-notification/index.ts').readAsStringSync();
      final createUrlSrc = File('supabase/functions/create-vnpay-url/index.ts').readAsStringSync();
      final vnpayIpnSrc = File('supabase/functions/vnpay-ipn/index.ts').readAsStringSync();
      final sepaySrc = File('supabase/functions/sepay-webhook/index.ts').readAsStringSync();

      expect(fcmSrc, contains('getCachedGoogleAccessToken'));
      expect(fcmSrc, contains('AbortSignal.timeout'));
      expect(fcmSrc, contains('Promise.all'));
      expect(fcmSrc, contains('authoritativeNotif'));

      expect(createUrlSrc, contains('vnpayConfigCache'));
      expect(createUrlSrc, contains('Promise.all'));
      expect(createUrlSrc, contains('has_building_role'));

      expect(vnpayIpnSrc, contains('tmnConfigCache'));
      expect(vnpayIpnSrc, contains('constantTimeEqual'));
      expect(vnpayIpnSrc, contains('verified_building_id: verifiedBuildingId'));
      expect(vnpayIpnSrc, isNot(contains('expected: expectedHash')));

      expect(sepaySrc, contains('getServiceSupabaseClient'));
      expect(sepaySrc, contains('AbortSignal.timeout'));
    });
  });
}
