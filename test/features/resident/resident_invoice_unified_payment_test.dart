import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vivona/core/widgets/unified_payment_sheet.dart';
import 'package:vivona/data/models/invoice_model.dart';
import 'package:vivona/data/models/apartment_model.dart';
import 'package:vivona/data/models/building_model.dart';
import 'package:vivona/data/providers/building_provider.dart';
import 'package:vivona/data/services/payment_service.dart';
import 'package:vivona/data/providers/payment_provider.dart';
import 'package:vivona/data/providers/resident_invoice_provider.dart';
import 'package:vivona/features/resident/screens/resident_invoice_detail_screen.dart';

class MockPaymentService extends PaymentService {
  final PaymentResult result;
  MockPaymentService(this.result);

  @override
  Future<PaymentResult> pay({
    required PaymentType type,
    required String referenceId,
    String paymentMethod = 'bank_transfer',
    String outcome = 'SUCCESS',
    String? failureReason,
  }) async {
    return result;
  }
}

void main() {
  testWidgets('ResidentInvoiceDetailScreen mở UnifiedPaymentSheet khi bấm THANH TOÁN NGAY', (tester) async {
    tester.view.physicalSize = const Size(800, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final invoice = InvoiceModel(
      id: 'inv-test-1',
      apartmentId: 'apt-01',
      period: '10/2026',
      dueDate: DateTime(2026, 10, 15),
      totalAmount: 1480000.0,
      status: 'unpaid',
      paymentCode: 'INV2610A0110001',
      createdAt: DateTime(2026, 10, 1),
      apartment: ApartmentModel(
        id: 'apt-01',
        code: 'A0110',
        buildingCode: 'A',
        floorNumber: 1,
        area: 75.0,
        isEmpty: false,
      ),
    );

    final mockPaymentResult = PaymentResult(
      success: true,
      transactionCode: 'DEMO-20261005-0001',
      transactionId: 'tx-001',
      amount: 1480000.0,
      title: 'Hóa đơn tháng 10/2026',
      paidAt: DateTime(2026, 10, 5, 22, 35),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          paymentServiceProvider.overrideWithValue(MockPaymentService(mockPaymentResult)),
          activeBuildingProvider.overrideWith((ref) => Future.value(
            BuildingModel(
              organizationId: 'org-01',
              id: 'bld-01',
              code: 'A',
              name: 'Tòa Landmark A',
              bankBin: '970418',
              bankName: 'BIDV',
              bankAccountNumber: '1234567890',
              bankAccountName: 'BQL VIVONA LANDMARK',
            ),
          )),
          residentInvoiceDetailProvider('inv-test-1').overrideWith(
            (ref) async => [
              {
                'id': 'item-1',
                'fee_type': 'Phí quản lý',
                'unit_price': 750000.0,
                'quantity': 1,
                'subtotal': 750000.0,
              },
              {
                'id': 'item-2',
                'fee_type': 'Tiền điện',
                'unit_price': 450000.0,
                'quantity': 1,
                'subtotal': 450000.0,
              },
            ],
          ),
        ],
        child: MaterialApp(
          home: ResidentInvoiceDetailScreen(invoice: invoice),
        ),
      ),
    );

    await tester.pumpAndSettle();

    // Nút THANH TOÁN NGAY hiển thị
    final payBtn = find.text('THANH TOÁN NGAY');
    expect(payBtn, findsOneWidget);

    // Bấm THANH TOÁN NGAY
    await tester.tap(payBtn);
    await tester.pumpAndSettle();

    // Mở UnifiedPaymentSheet
    expect(find.text('Thanh toán hóa đơn'), findsOneWidget);
    expect(find.text('Chuyển khoản VietQR (Napas 247)'), findsOneWidget);
    expect(find.descendant(of: find.byType(UnifiedPaymentSheet), matching: find.text('Phí quản lý')), findsOneWidget);

    // Bấm GỬI THÔNG BÁO THANH TOÁN trong sheet
    final submitPaymentBtn = find.text('GỬI THÔNG BÁO THANH TOÁN');
    await tester.ensureVisible(submitPaymentBtn);
    await tester.tap(submitPaymentBtn);
    await tester.pump();
    expect(find.text('Đang gửi thông báo thanh toán...'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 1600));
    await tester.pumpAndSettle();

    // Thành công
    expect(find.text('Thanh toán thành công'), findsOneWidget);
    expect(find.text('DEMO-20261005-0001'), findsOneWidget);
  });
}
