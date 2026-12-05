import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vivona/core/widgets/app_storage_image.dart';
import 'package:vivona/core/widgets/payment/vietqr_transfer_panel.dart';
import 'package:vivona/data/models/announcement_model.dart';
import 'package:vivona/data/models/apartment_model.dart';
import 'package:vivona/data/models/invoice_model.dart';
import 'package:vivona/data/models/user_model.dart';
import 'package:vivona/data/providers/accounting_workstation_provider.dart';
import 'package:vivona/data/providers/announcement_provider.dart';
import 'package:vivona/data/providers/auth_provider.dart';
import 'package:vivona/data/providers/dashboard_providers.dart';
import 'package:vivona/data/providers/management_provider.dart';
import 'package:vivona/data/providers/payment_provider.dart';
import 'package:vivona/features/management/screens/accounting_web_workstation_screen.dart';
import 'package:vivona/features/resident/widgets/sticky_emergency_bar.dart';

class _FakeAuthNotifier extends StateNotifier<AsyncValue<UserModel?>>
    implements AuthNotifier {
  _FakeAuthNotifier(UserModel user) : super(AsyncValue.data(user));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('Phase 5B Cross-Review Flutter Data & UI Regression Tests', () {
    test('rawInvoicesStream dùng Stream.multi hỗ trợ nhiều subscriber liên tiếp', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final stream = container.read(rawInvoicesStream);
      final first = await stream.first;
      final second = await stream.first;

      expect(first, isA<List<Map<String, dynamic>>>());
      expect(second, isA<List<Map<String, dynamic>>>());
    });

    test('AppStorageImage.clearCache hoàn tất async an toàn không lỗi', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final tempDir = await Directory.systemTemp.createTemp('vivona_cache_test_');
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => tempDir.path);
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      await AppStorageImage.clearCache();
      expect(AppStorageImage.cacheSize, 0);
    });

    testWidgets(
      'StickyEmergencyBar đạt nút chạm >= 48dp và hiển thị tốt trên Dark Mode',
      (tester) async {
        final now = DateTime(2026, 12, 5);
        final emergency = AnnouncementModel(
          id: 'ann-emg-1',
          title: 'Bảo trì điện khẩn cấp Block A',
          content: 'Tạm ngắt điện 30 phút để kiểm tra trạm biến áp.',
          category: 'emergency',
          isUrgent: true,
          createdAt: now,
          eventStartAt: now,
          eventEndAt: now.add(const Duration(hours: 2)),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              activeEmergencyAnnouncementsProvider.overrideWithValue([emergency]),
            ],
            child: MaterialApp(
              theme: ThemeData.dark(useMaterial3: true),
              home: const Scaffold(body: StickyEmergencyBar()),
            ),
          ),
        );

        final detailBtn = find.widgetWithText(TextButton, 'Chi tiết');
        expect(detailBtn, findsOneWidget);
        expect(tester.getSize(detailBtn).height, greaterThanOrEqualTo(48));
      },
    );

    testWidgets(
      'AccountingWebWorkstationScreen không chặn ký tự "/" trong ô tìm kiếm và onSelectAll chỉ chọn trang hiện tại',
      (tester) async {
        final now = DateTime(2026, 12, 1);
        final mockInvoices = List.generate(
          30,
          (i) => InvoiceModel(
            id: 'inv-$i',
            apartmentId: 'apt-$i',
            period: '12/2026',
            dueDate: now.add(const Duration(days: 5)),
            totalAmount: 1500000,
            status: 'unpaid',
            createdAt: now,
            paymentCode: 'INV2612A01${i.toString().padLeft(2, '0')}',
            apartment: ApartmentModel(
              id: 'apt-$i',
              code: 'A01${i.toString().padLeft(2, '0')}',
              buildingCode: 'A',
              floorNumber: 1,
            ),
          ),
        );

        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final container = ProviderContainer(
          overrides: [
            authProvider.overrideWith(
              (ref) => _FakeAuthNotifier(
                UserModel(id: 'admin-01', fullName: 'Kế toán trưởng', role: 'admin'),
              ),
            ),
            accountingWorkstationRawInvoicesProvider.overrideWith(
              (ref) async => mockInvoices,
            ),
            residentsProvider.overrideWith((ref) async => const []),
            paymentTransactionsProvider.overrideWith((ref) async => const []),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const MaterialApp(
              home: SizedBox(
                width: 1280,
                height: 900,
                child: AccountingWebWorkstationScreen(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Chặn "/" ngoài TextField, nhưng cho phép gõ "/" khi đang focus ô tìm kiếm
        final searchField = find.byType(TextField).first;
        await tester.tap(searchField);
        await tester.pump();
        await tester.enterText(searchField, '12/2026');
        await tester.pump(const Duration(milliseconds: 350));
        expect(container.read(accountingWorkstationFilterProvider).searchQuery, '12/2026');

        await tester.enterText(searchField, '');
        await tester.pump(const Duration(milliseconds: 350));

        // Select All trên DataTable chỉ chọn 25 dòng của trang hiện tại (không chọn hết 30 dòng)
        final headerCheckbox = find.byType(Checkbox).first;
        await tester.tap(headerCheckbox);
        await tester.pump();
        expect(container.read(selectedInvoiceIdsProvider).length, 25);

        // Esc xóa chọn nhanh
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(container.read(selectedInvoiceIdsProvider), isEmpty);
      },
    );

    testWidgets(
      'VietQrTransferPanel render thẻ QR nền trắng tách biệt khỏi các chip thao tác',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: const Scaffold(
              body: SingleChildScrollView(
                child: VietQrTransferPanel(
                  hasBankConfig: true,
                  hasValidMemo: true,
                  vietQrString: '00020101021238570010A000000727',
                  bankName: 'BIDV',
                  bankAccountNumber: '1234567890',
                  bankAccountName: 'BQL VIVONA',
                  cleanMemo: 'VIVONA A0110 T12',
                  amount: 1500000,
                ),
              ),
            ),
          ),
        );

        expect(find.byType(RepaintBoundary), findsWidgets);
        expect(find.textContaining('1.500.000'), findsOneWidget);
        expect(find.text('Lưu ảnh QR'), findsOneWidget);
        expect(find.text('Chia sẻ QR'), findsOneWidget);
      },
    );
  });
}
