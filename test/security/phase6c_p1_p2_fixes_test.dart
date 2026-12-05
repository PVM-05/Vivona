import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:vivona/core/widgets/photo_viewer_screen.dart';
import 'package:vivona/data/models/accounting_workstation_model.dart';
import 'package:vivona/data/models/apartment_model.dart';
import 'package:vivona/data/models/invoice_model.dart';
import 'package:vivona/data/models/user_model.dart';
import 'package:vivona/data/providers/parking_provider.dart';
import 'package:vivona/data/services/accounting_export_service.dart';
import 'package:vivona/data/services/data_privacy_service.dart';

class _MockPrivacySource extends Mock implements DataPrivacySource {}

void main() {
  group('Phase 6C P1/P2 Regression Tests', () {
    test('AccountingWorkstationSummary.fromRows loại bỏ hóa đơn cancelled khỏi tổng thu và chưa thu', () {
      final now = DateTime(2026, 12, 5);
      final rows = [
        InvoiceTableRowItem(
          id: 'i1',
          apartmentCode: 'A0101',
          residentName: 'Nguyễn Văn A',
          period: '12/2026',
          totalAmount: 1000000,
          status: 'paid',
          displayStatus: 'Đã thanh toán',
          vietQrCode: 'INV2612A0101',
          createdAt: now,
        ),
        InvoiceTableRowItem(
          id: 'i2',
          apartmentCode: 'A0102',
          residentName: 'Trần Văn B',
          period: '12/2026',
          totalAmount: 500000,
          status: 'cancelled',
          displayStatus: 'Đã hủy',
          vietQrCode: 'INV2612A0102',
          createdAt: now,
        ),
      ];

      final summary = AccountingWorkstationSummary.fromRows(rows);
      expect(summary.totalInvoices, 1);
      expect(summary.totalAmount, 1000000);
      expect(summary.paidAmount, 1000000);
      expect(summary.unpaidAmount, 0);
      expect(summary.collectionRate, 100.0);
    });

    test('AccountingExportService tạo Excel thành công cho overdue và cancelled', () {
      final now = DateTime(2026, 12, 5);
      final service = AccountingExportService();
      final bytes = service.generateExcelBytes(
        invoices: [
          InvoiceModel(
            id: 'i1',
            apartmentId: 'a1',
            period: '12/2026',
            dueDate: now,
            totalAmount: 1000000,
            status: 'overdue',
            createdAt: now,
            apartment: ApartmentModel(
              id: 'a1',
              code: 'A0101',
              buildingCode: 'A',
              floorNumber: 1,
            ),
          ),
          InvoiceModel(
            id: 'i2',
            apartmentId: 'a2',
            period: '12/2026',
            dueDate: now,
            totalAmount: 500000,
            status: 'cancelled',
            createdAt: now,
            apartment: ApartmentModel(
              id: 'a2',
              code: 'A0102',
              buildingCode: 'A',
              floorNumber: 1,
            ),
          ),
        ],
        buildingName: 'Vivona Tower',
        period: '12/2026',
      );
      expect(bytes, isNotEmpty);
    });

    test('ParkingFilter.copyWith hỗ trợ clearZone và clearType để bỏ chọn chip', () {
      const filter = ParkingFilter(zone: 'B1', type: 'car', status: 'available');
      final cleared = filter.copyWith(clearZone: true, clearType: true);
      expect(cleared.zone, isNull);
      expect(cleared.type, isNull);
      expect(cleared.status, 'available');
    });

    test('DataPrivacyService.exportUserData fail-closed khi nguồn dữ liệu lỗi', () async {
      final mockSource = _MockPrivacySource();
      final user = UserModel(id: 'u-1', fullName: 'Cư dân', role: 'resident');
      when(() => mockSource.fetchApartments('u-1'))
          .thenThrow(Exception('Database unreachable'));
      when(() => mockSource.fetchVehicles('u-1')).thenAnswer((_) async => []);
      when(() => mockSource.fetchIssues('u-1')).thenAnswer((_) async => []);

      final service = DataPrivacyService(source: mockSource);
      expect(
        () => service.exportUserData(user: user),
        throwsA(isA<Exception>()),
      );
    });

    testWidgets('PhotoViewerScreen xử lý nhiều URL rỗng không trùng Hero tag', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: PhotoViewerScreen(
            imageUrls: ['', ''],
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
