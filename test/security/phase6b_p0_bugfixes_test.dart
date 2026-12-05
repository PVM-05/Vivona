import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vivona/core/sync/offline_sync_manager.dart';
import 'package:vivona/core/sync/offline_sync_queue_storage.dart';
import 'package:vivona/data/contracts/booking_rpc_contracts.dart';
import 'package:vivona/data/models/announcement_model.dart';
import 'package:vivona/data/models/building_model.dart';
import 'package:vivona/data/models/financial_aging_report_model.dart';
import 'package:vivona/data/models/user_model.dart';
import 'package:vivona/data/providers/announcement_provider.dart';
import 'package:vivona/data/providers/auth_provider.dart';
import 'package:vivona/data/providers/building_provider.dart';
import 'package:vivona/data/providers/financial_report_provider.dart';
import 'package:vivona/data/providers/resident_apartment_provider.dart';

class _StubAuthNotifier extends StateNotifier<AsyncValue<UserModel?>>
    implements AuthNotifier {
  _StubAuthNotifier(UserModel? user) : super(AsyncValue.data(user));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('Phase 6B P0 Bugfix Regression Tests', () {
    test('DebtorApartmentModel.fromJson chuẩn hóa risk_level và FinancialReportFilter.copyWith xóa lọc được', () {
      final d1 = DebtorApartmentModel.fromJson({
        'apartment_id': 'apt-1',
        'apartment_code': 'A0101',
        'risk_level': '0_to_30',
      });
      final d2 = DebtorApartmentModel.fromJson({
        'apartment_id': 'apt-2',
        'apartment_code': 'A0102',
        'risk_level': '31_to_60',
      });
      final d3 = DebtorApartmentModel.fromJson({
        'apartment_id': 'apt-3',
        'apartment_code': 'A0103',
        'risk_level': '61_to_90',
      });
      final d4 = DebtorApartmentModel.fromJson({
        'apartment_id': 'apt-4',
        'apartment_code': 'A0104',
        'risk_level': 'over_90',
      });

      expect(d1.riskLevel, '0_30');
      expect(d2.riskLevel, '31_60');
      expect(d2.riskLevelText, 'Quá hạn 31-60 ngày');
      expect(d3.riskLevel, '61_90');
      expect(d3.riskLevelText, 'Quá hạn 61-90 ngày');
      expect(d4.riskLevel, 'over_90');

      const initial = FinancialReportFilter(
        period: '04/2026',
        bucketFilter: '31_60',
      );
      final cleared = initial.copyWith(clearPeriod: true, clearBucketFilter: true);
      expect(cleared.period, isNull);
      expect(cleared.bucketFilter, isNull);
    });

    test('UserModel.isManagement nhận diện đúng staff, receptionist, security, manager, owner', () {
      for (final role in ['staff', 'receptionist', 'security', 'manager', 'owner']) {
        final user = UserModel(id: 'u-$role', fullName: 'Test $role', role: role);
        expect(user.isManagement, isTrue, reason: 'Role $role phải thuộc nhóm isManagement');
      }
      final resident = UserModel(id: 'u-res', fullName: 'Cư dân', role: 'resident');
      expect(resident.isManagement, isFalse);
    });

    test('CancelAmenityBookingRequestDto không gửi p_reason thừa lên RPC 1 tham số', () {
      const dto = CancelAmenityBookingRequestDto(
        bookingId: 'bk-1234',
        reason: 'Khách đổi lịch',
      );
      final params = dto.toRpcParams();
      expect(params, {'p_booking_id': 'bk-1234'});
      expect(params.containsKey('p_reason'), isFalse);
    });

    test('OfflineSyncManager.syncNow phục hồi từ trạng thái offline và đồng bộ lại hàng đợi', () async {
      SharedPreferences.setMockInitialValues({});
      final storage = OfflineSyncQueueStorage();
      final manager = OfflineSyncManager(storage: storage);

      bool failNetwork = true;
      manager.registerExecutor('create_issue', (_) async {
        if (failNetwork) {
          throw Exception('SocketException: Network is unreachable');
        }
      });

      await manager.enqueueAction(
        actionType: 'create_issue',
        endpoint: 'issue_reports',
        payload: {'title': 'Hỏng đèn hành lang'},
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(manager.currentState.isOnline, isFalse);
      expect(manager.currentState.pendingCount, 1);

      failNetwork = false;
      final res = await manager.syncNow();
      expect(res.successCount, 1);
      expect(manager.currentState.isOnline, isTrue);
      expect(manager.currentState.pendingCount, 0);

      manager.dispose();
    });

    test('residentAnnouncementsProvider hỗ trợ targetType block và floor', () async {
      final now = DateTime(2026, 12, 5);
      final announcements = [
        AnnouncementModel(
          id: 'a-block',
          title: 'Bảo trì Block A',
          content: 'Nội dung Block A',
          isUrgent: false,
          targetType: 'block',
          targetValue: 'A',
          createdAt: now,
        ),
        AnnouncementModel(
          id: 'a-floor',
          title: 'Vệ sinh Tầng 5',
          content: 'Nội dung Tầng 5',
          isUrgent: false,
          targetType: 'floor',
          targetValue: '5',
          createdAt: now,
        ),
        AnnouncementModel(
          id: 'a-other-floor',
          title: 'Vệ sinh Tầng 9',
          content: 'Không thuộc tầng cư dân',
          isUrgent: false,
          targetType: 'floor',
          targetValue: '09',
          createdAt: now,
        ),
      ];

      final container = ProviderContainer(
        overrides: [
          announcementsStreamProvider.overrideWith(
            (ref) => Stream.value(announcements),
          ),
          residentApartmentsProvider.overrideWith(
            (ref) async => [
              {
                'apartment_id': 'apt-a0510',
                'apartments': {
                  'id': 'apt-a0510',
                  'code': 'A0510',
                  'building_code': 'A',
                  'floor_number': 5,
                  'building_id': 'bld-1',
                },
              },
            ],
          ),
          currentSelectedApartmentProvider.overrideWith((ref) => null),
          residentBuildingIdProvider.overrideWith((ref) => 'bld-1'),
        ],
      );
      addTearDown(container.dispose);

      await container.read(announcementsStreamProvider.future);
      await container.read(residentApartmentsProvider.future);
      final filtered = container.read(residentAnnouncementsProvider).valueOrNull ?? [];

      expect(filtered.map((e) => e.id).toList(), ['a-block', 'a-floor']);
    });

    test('activeBuildingIdProvider tự đồng bộ sang tòa nhà thật được phân quyền', () async {
      const tenantBuildingId = '11111111-1111-1111-1111-111111111111';
      final container = ProviderContainer(
        overrides: [
          authProvider.overrideWith(
            (ref) => _StubAuthNotifier(
              UserModel(id: 'mgr-1', fullName: 'Quản lý', role: 'management'),
            ),
          ),
          userBuildingsProvider.overrideWith(
            (ref) async => [
              BuildingModel(
                id: tenantBuildingId,
                organizationId: 'org-1',
                name: 'Vivona Tower B',
                code: 'VTB',
              ),
            ],
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(activeBuildingIdProvider);
      await container.read(userBuildingsProvider.future);
      await Future<void>.delayed(Duration.zero);

      expect(container.read(activeBuildingIdProvider), tenantBuildingId);
    });
  });
}
