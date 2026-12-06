import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vivona/core/security/visitor_pass_token_service.dart';
import 'package:vivona/core/sync/offline_sync_manager.dart';
import 'package:vivona/core/sync/offline_sync_queue_storage.dart';
import 'package:vivona/core/utils/handover_pdf_builder.dart';
import 'package:vivona/core/utils/issue_smart_triage_engine.dart';
import 'package:vivona/core/widgets/payment/vietqr_transfer_panel.dart';
import 'package:vivona/data/models/accounting_workstation_model.dart';
import 'package:vivona/data/models/announcement_model.dart';
import 'package:vivona/data/models/apartment_handover_model.dart';
import 'package:vivona/data/models/apartment_model.dart';
import 'package:vivona/data/models/financial_aging_report_model.dart';
import 'package:vivona/data/models/handover_item_model.dart';
import 'package:vivona/data/models/invoice_model.dart';
import 'package:vivona/data/models/issue_rating_model.dart';
import 'package:vivona/data/providers/announcement_provider.dart';
import 'package:vivona/data/providers/financial_report_provider.dart';
import 'package:vivona/data/providers/parking_provider.dart';
import 'package:vivona/data/providers/resident_apartment_provider.dart';
import 'package:vivona/data/services/accounting_export_service.dart';
import 'package:vivona/features/resident/widgets/sticky_emergency_bar.dart';

void main() {
  group('5 Luồng Nghiệp Vụ Thương Mại Trọng Yếu (E2E BQL ↔ Cư Dân)', () {
    testWidgets(
      'Flow 1: Thu phí, VietQR, Đối soát Kế toán & Báo cáo Tuổi nợ',
      (tester) async {
        final now = DateTime(2026, 12, 6);
        final rows = [
          InvoiceTableRowItem(
            id: 'inv-1',
            apartmentCode: 'A0101',
            residentName: 'Nguyễn Văn A',
            period: '12/2026',
            totalAmount: 2000000,
            status: 'paid',
            displayStatus: 'Đã thanh toán',
            vietQrCode: 'INV2612A0101',
            createdAt: now,
          ),
          InvoiceTableRowItem(
            id: 'inv-2',
            apartmentCode: 'A0102',
            residentName: 'Trần Văn B',
            period: '12/2026',
            totalAmount: 1500000,
            status: 'overdue',
            displayStatus: 'Quá hạn',
            vietQrCode: 'INV2612A0102',
            createdAt: now,
          ),
          InvoiceTableRowItem(
            id: 'inv-3',
            apartmentCode: 'A0103',
            residentName: 'Lê Văn C',
            period: '12/2026',
            totalAmount: 999000,
            status: 'cancelled',
            displayStatus: 'Đã hủy',
            vietQrCode: 'INV2612A0103',
            createdAt: now,
          ),
        ];

        final summary = AccountingWorkstationSummary.fromRows(rows);
        expect(summary.totalInvoices, 2);
        expect(summary.totalAmount, 3500000);
        expect(summary.paidAmount, 2000000);
        expect(summary.overdueAmount, 1500000);

        final excelBytes = AccountingExportService().generateExcelBytes(
          invoices: [
            InvoiceModel(
              id: 'inv-2',
              apartmentId: 'apt-2',
              period: '12/2026',
              dueDate: now.subtract(const Duration(days: 5)),
              totalAmount: 1500000,
              status: 'overdue',
              createdAt: now,
              apartment: ApartmentModel(
                id: 'apt-2',
                code: 'A0102',
                buildingCode: 'A',
                floorNumber: 1,
              ),
            ),
          ],
          buildingName: 'Vivona Tower',
          period: '12/2026',
        );
        expect(excelBytes, isNotEmpty);

        final debtor = DebtorApartmentModel.fromJson({
          'apartment_id': 'apt-2',
          'apartment_code': 'A0102',
          'risk_level': '31_to_60',
          'total_debt': 1500000,
        });
        expect(debtor.riskLevel, '31_60');
        expect(debtor.riskLevelText, 'Quá hạn 31-60 ngày');

        const filter = FinancialReportFilter(period: '12/2026', bucketFilter: '31_60');
        final cleared = filter.copyWith(clearPeriod: true, clearBucketFilter: true);
        expect(cleared.period, isNull);
        expect(cleared.bucketFilter, isNull);

        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: VietQrTransferPanel(
                  hasBankConfig: true,
                  hasValidMemo: true,
                  vietQrString: '00020101021238570010A000000727',
                  bankName: 'BIDV',
                  bankAccountNumber: '1234567890',
                  bankAccountName: 'BQL VIVONA',
                  cleanMemo: 'VIVONA A0102 T12',
                  amount: 1500000,
                ),
              ),
            ),
          ),
        );
        expect(find.text('BIDV'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Flow 2: Thông báo BQL theo Block/Tầng & StickyEmergencyBar cư dân',
      (tester) async {
        final now = DateTime(2026, 12, 6);
        final notices = [
          AnnouncementModel(
            id: 'n-normal',
            buildingId: 'bld-1',
            title: 'Lịch thu phí tháng 12',
            content: 'Thông báo thu phí định kỳ.',
            isUrgent: false,
            targetType: 'block',
            targetValue: 'A',
            isPinned: false,
            createdAt: now,
          ),
          AnnouncementModel(
            id: 'n-emg-pinned',
            buildingId: 'bld-1',
            title: 'Ngắt nước khẩn cấp tầng 5',
            content: 'Sửa ống trục đứng tầng 5.',
            isUrgent: true,
            category: 'emergency',
            targetType: 'floor',
            targetValue: '05',
            isPinned: true,
            createdAt: now.subtract(const Duration(hours: 2)),
          ),
          AnnouncementModel(
            id: 'n-other-block',
            buildingId: 'bld-1',
            title: 'Bảo trì Block B',
            content: 'Chỉ dành cho Block B.',
            isUrgent: true,
            targetType: 'block',
            targetValue: 'B',
            createdAt: now,
          ),
        ];

        final containerA = ProviderContainer(
          overrides: [
            announcementsStreamProvider.overrideWith((ref) => Stream.value(notices)),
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
        addTearDown(containerA.dispose);

        await containerA.read(announcementsStreamProvider.future);
        await containerA.read(residentApartmentsProvider.future);
        final residentANotices =
            containerA.read(residentAnnouncementsProvider).valueOrNull ?? [];

        expect(
          residentANotices.map((e) => e.id).toList(),
          ['n-normal', 'n-emg-pinned'],
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              announcementsStreamProvider.overrideWith(
                (ref) => Stream.value(notices),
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
            child: const MaterialApp(
              home: Scaffold(
                body: Column(
                  children: [StickyEmergencyBar(topSafeArea: false)],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('Ngắt nước khẩn cấp tầng 5'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    test('Flow 3: Sự cố khẩn cấp AI Triage → Đánh giá dịch vụ & tên người gửi', () {
      final triage = IssueSmartTriageEngine.triage(
        'Có mùi khét và chập điện tóe lửa ở tủ điện hành lang tầng 5',
      );
      expect(triage.isHazardous, isTrue);
      expect(triage.priority, 'high');

      final rating = IssueRatingModel.fromJson({
        'id': 'rat-1',
        'issue_report_id': 'iss-1',
        'reporter_id': 'res-1',
        'speed_rating': 5,
        'attitude_rating': 4,
        'quality_rating': 5,
        'overall_rating': 4.7,
        'created_at': '2026-12-06T08:00:00Z',
        'users': {'full_name': 'Nguyễn Minh Cư Dân'},
      });
      expect(rating.reporterName, 'Nguyễn Minh Cư Dân');
      expect(rating.overallRating, 4.7);
    });

    test('Flow 4: BQL tạo Biên bản bàn giao đầy đủ hạng mục → Xuất PDF hợp lệ', () async {
      final handover = ApartmentHandoverModel(
        id: '11111111-1111-4111-8111-111111111111',
        apartmentId: 'apt-a0110',
        buildingId: 'bld-1',
        residentId: 'res-a0110',
        handoverType: 'move_in',
        reportCode: 'HO-202612-00001',
        handoverDate: DateTime(2026, 12, 6),
        conductedBy: 'staff-1',
        initialElectricityReading: 120,
        initialWaterReading: 15,
        status: 'pending_resident',
        lookupCode: 'HK-20261206',
        apartmentCode: 'A0110',
        residentName: 'Nguyễn Văn A',
        staffName: 'Trần Kỹ Thuật',
        items: const [
          HandoverItemModel(
            id: 'item-1',
            handoverId: '11111111-1111-4111-8111-111111111111',
            itemName: 'Điều hòa Daikin 12000BTU',
            roomArea: 'living_room',
            quantity: 1,
            condition: 'good',
          ),
        ],
      );

      final pdfBytes = await HandoverPdfBuilder.buildHandoverReportPdf(
        handover: handover,
        items: handover.items,
      );
      expect(pdfBytes.length, greaterThan(500));
      expect(ascii.decode(pdfBytes.sublist(0, 5)), '%PDF-');
    });

    test('Flow 5: Vé khách QR ký HMAC + Bộ lọc Bãi xe + Phục hồi Offline Sync', () async {
      final qr = VisitorPassTokenService.generateSignedQrPayload(
        passCode: 'VP-202612-00001',
        issuedAt: DateTime(2026, 12, 6, 10),
        expiresAt: DateTime(2026, 12, 6, 18),
      );
      final parsed = VisitorPassTokenService.verifyAndParseQrPayload(
        qr,
        now: DateTime(2026, 12, 6, 12),
      );
      expect(parsed.isValid, isTrue);
      expect(parsed.passCode, 'VP-202612-00001');

      const parkingFilter = ParkingFilter(zone: 'B1', type: 'car');
      final resetParking = parkingFilter.copyWith(clearZone: true, clearType: true);
      expect(resetParking.zone, isNull);
      expect(resetParking.type, isNull);

      SharedPreferences.setMockInitialValues({});
      final sync = OfflineSyncManager(storage: OfflineSyncQueueStorage());
      bool isNetDown = true;
      sync.registerExecutor('log_meter_reading', (_) async {
        if (isNetDown) throw Exception('SocketException: Offline');
      });

      await sync.enqueueAction(
        actionType: 'log_meter_reading',
        endpoint: 'record_meter_reading',
        payload: {'p_apartment_id': 'apt-1'},
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(sync.currentState.isOnline, isFalse);

      isNetDown = false;
      final res = await sync.syncNow();
      expect(res.successCount, 1);
      expect(sync.currentState.isOnline, isTrue);
      expect(sync.currentState.pendingCount, 0);
      sync.dispose();
    });
  });
}
