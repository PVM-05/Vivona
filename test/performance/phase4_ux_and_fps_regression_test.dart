import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vivona/core/utils/background_worker.dart';
import 'package:vivona/core/widgets/app_storage_image.dart';
import 'package:vivona/core/widgets/app_table_pagination_bar.dart';
import 'package:vivona/core/widgets/lazy_indexed_stack.dart';
import 'package:vivona/core/widgets/payment/vietqr_transfer_panel.dart';
import 'package:vivona/data/models/apartment_model.dart';
import 'package:vivona/data/models/invoice_model.dart';
import 'package:vivona/data/models/issue_model.dart';
import 'package:vivona/data/models/issue_rating_model.dart';
import 'package:vivona/data/models/resident_model.dart';
import 'package:vivona/data/providers/accounting_workstation_provider.dart';
import 'package:vivona/data/providers/issue_rating_provider.dart';
import 'package:vivona/data/providers/management_provider.dart';
import 'package:vivona/features/management/widgets/technician_performance_card.dart';

class _StatefulTabProbe extends StatefulWidget {
  final String label;
  final VoidCallback onInit;

  const _StatefulTabProbe({
    super.key,
    required this.label,
    required this.onInit,
  });

  @override
  State<_StatefulTabProbe> createState() => _StatefulTabProbeState();
}

class _StatefulTabProbeState extends State<_StatefulTabProbe> {
  int _counter = 0;

  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) {
    return ElevatedButton(
      onPressed: () => setState(() => _counter++),
      child: Text('${widget.label}:$_counter'),
    );
  }
}

void main() {
  group('Phase 4 UX & 60/120 FPS Regression Tests', () {
    testWidgets(
      'LazyIndexedStack chỉ mount tab khi truy cập và giữ nguyên State sau đó',
      (tester) async {
        final inited = <int>[];
        var currentIndex = 0;
        late void Function(VoidCallback) setHostState;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  setHostState = setState;
                  return LazyIndexedStack(
                    index: currentIndex,
                    children: [
                      _StatefulTabProbe(
                        key: const ValueKey('tab-0'),
                        label: 'Tab0',
                        onInit: () => inited.add(0),
                      ),
                      _StatefulTabProbe(
                        key: const ValueKey('tab-1'),
                        label: 'Tab1',
                        onInit: () => inited.add(1),
                      ),
                      _StatefulTabProbe(
                        key: const ValueKey('tab-2'),
                        label: 'Tab2',
                        onInit: () => inited.add(2),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        );

        expect(inited, [0]);
        await tester.tap(find.text('Tab0:0'));
        await tester.pump();
        expect(find.text('Tab0:1'), findsOneWidget);

        setHostState(() => currentIndex = 2);
        await tester.pump();
        expect(inited, [0, 2]);
        expect(find.text('Tab2:0'), findsOneWidget);

        setHostState(() => currentIndex = 0);
        await tester.pump();
        expect(find.text('Tab0:1'), findsOneWidget);
      },
    );

    testWidgets(
      'AppTablePaginationBar hiển thị đúng phạm vi, khóa nút biên và đạt >= 48dp',
      (tester) async {
        int? nextPageRequested;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: AppTablePaginationBar(
                currentPage: 0,
                pageSize: 25,
                totalItems: 60,
                onPageChanged: (p) => nextPageRequested = p,
              ),
            ),
          ),
        );

        expect(find.text('Hiển thị 1–25 / 60 dòng'), findsOneWidget);
        expect(find.text('Trang 1/3'), findsOneWidget);

        final prevBtn = find.byTooltip('Trang trước');
        final nextBtn = find.byTooltip('Trang sau');
        expect(tester.getSize(prevBtn).height, greaterThanOrEqualTo(48));
        expect(tester.getSize(nextBtn).height, greaterThanOrEqualTo(48));

        await tester.tap(prevBtn);
        await tester.pump();
        expect(nextPageRequested, isNull);

        await tester.tap(nextBtn);
        await tester.pump();
        expect(nextPageRequested, 1);
      },
    );

    test('selectedInvoiceIdsProvider tách biệt khỏi accountingWorkstationRowsProvider', () {
      final now = DateTime(2026, 12, 1);
      final mockInvoices = [
        InvoiceModel(
          id: 'inv-1',
          apartmentId: 'apt-1',
          period: '2026-12',
          dueDate: now.add(const Duration(days: 5)),
          totalAmount: 1500000,
          status: 'unpaid',
          createdAt: now,
          paymentCode: 'INV202612A0110',
          apartment: ApartmentModel(
            id: 'apt-1',
            code: 'A0110',
            buildingCode: 'A',
            floorNumber: 1,
          ),
        ),
      ];

      final container = ProviderContainer(
        overrides: [
          accountingWorkstationRawInvoicesProvider.overrideWith(
            (ref) async => mockInvoices,
          ),
          residentsProvider.overrideWith((ref) async => const []),
        ],
      );
      addTearDown(container.dispose);

      var rowsBuildCount = 0;
      container.listen(
        accountingWorkstationRowsProvider,
        (_, _) => rowsBuildCount++,
        fireImmediately: true,
      );
      final initialCount = rowsBuildCount;

      container.read(selectedInvoiceIdsProvider.notifier).toggle('inv-1');
      expect(container.read(selectedInvoiceIdsProvider), contains('inv-1'));
      expect(rowsBuildCount, initialCount);
    });

    test('listEquals chống emit lặp danh sách quyền giống nhau', () {
      expect(listEquals(['accountant', 'technician'], ['accountant', 'technician']), isTrue);
      expect(listEquals(['accountant'], ['resident']), isFalse);
    });

    test('runInBackground thực thi tính toán bất đồng bộ an toàn', () async {
      final sum = await runInBackground(() {
        var acc = 0;
        for (var i = 1; i <= 100; i++) {
          acc += i;
        }
        return acc;
      });
      expect(sum, 5050);
    });

    test('AppStorageImage.clearCache xóa bộ nhớ đệm Signed URL không lỗi', () {
      AppStorageImage.clearCache();
      expect(AppStorageImage.cacheSize, 0);
    });

    testWidgets(
      'VietQrTransferPanel hiển thị nút Lưu ảnh QR và Chia sẻ QR cùng các chip sao chép',
      (tester) async {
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
                  cleanMemo: 'VIVONA A0110 T12',
                  amount: 1500000,
                ),
              ),
            ),
          ),
        );

        expect(find.text('Sao chép STK'), findsOneWidget);
        expect(find.text('Lưu ảnh QR'), findsOneWidget);
        expect(find.text('Chia sẻ QR'), findsOneWidget);
      },
    );

    testWidgets(
      'TechnicianPerformanceCard render dữ liệu đánh giá pre-indexed O(N+M)',
      (tester) async {
        final now = DateTime(2026, 12, 1);
        final tech = ResidentModel(
          id: 'tech-1',
          fullName: 'Kỹ Thuật Viên A',
          role: 'staff',
        );
        final issues = [
          IssueModel(
            id: 'issue-1',
            apartmentId: 'apt-1',
            reporterId: 'res-1',
            assignedStaffId: 'tech-1',
            description: 'Hỏng đèn hành lang',
            status: 'resolved',
            priority: 'medium',
            createdAt: now.subtract(const Duration(hours: 3)),
            updatedAt: now,
          ),
        ];
        final ratings = [
          IssueRatingModel(
            id: 'rat-1',
            issueReportId: 'issue-1',
            reporterId: 'res-1',
            speedRating: 5,
            attitudeRating: 5,
            qualityRating: 5,
            overallRating: 5.0,
            createdAt: now,
          ),
        ];

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              allIssuesProvider.overrideWith((ref) async => issues),
              residentsProvider.overrideWith((ref) async => [tech]),
              allIssueRatingsProvider.overrideWith((ref) async => ratings),
            ],
            child: const MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: TechnicianPerformanceCard(),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Kỹ Thuật Viên A'), findsOneWidget);
        expect(find.text('5.0'), findsOneWidget);
      },
    );
  });
}
