import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vivona/data/models/user_model.dart';
import 'package:vivona/data/models/invoice_model.dart';
import 'package:vivona/data/models/issue_model.dart';
import 'package:vivona/data/models/announcement_model.dart';
import 'package:vivona/data/models/equipment_maintenance_task_model.dart';
import 'package:vivona/data/providers/auth_provider.dart';
import 'package:vivona/data/providers/equipment_provider.dart';
import 'package:vivona/data/providers/resident_invoice_provider.dart';
import 'package:vivona/data/providers/resident_issue_provider.dart';
import 'package:vivona/data/providers/announcement_provider.dart';
import 'package:vivona/data/providers/link_request_provider.dart';
import 'package:vivona/data/providers/notification_provider.dart';
import 'package:vivona/data/providers/resident_apartment_provider.dart';
import 'package:vivona/features/resident/screens/resident_home_screen.dart';
import 'package:vivona/features/resident/widgets/equipment_interruption_banner.dart';
import 'package:vivona/features/resident/widgets/home/resident_home_quick_actions_row.dart';

class FakeAuthNotifier extends StateNotifier<AsyncValue<UserModel?>> implements AuthNotifier {
  FakeAuthNotifier(UserModel user) : super(AsyncValue.data(user));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeResidentLinkNotifier extends StateNotifier<ResidentLinkStatus> implements ResidentLinkNotifier {
  FakeResidentLinkNotifier() : super(ResidentLinkStatus(status: LinkStatus.linked));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final testUser = UserModel(
    id: 'user-res-1',
    fullName: 'Nguyễn Văn A',
    phone: '0901234567',
    role: 'resident',
  );

  final testInvoice = InvoiceModel(
    id: 'inv-1',
    apartmentId: 'apt-1',
    period: '10/2026',
    dueDate: DateTime(2026, 10, 25),
    totalAmount: 1800000.0,
    status: 'unpaid',
    createdAt: DateTime(2026, 10, 1),
  );

  Widget createWidgetUnderTest() {
    return ProviderScope(
      overrides: [
        authProvider.overrideWith((ref) => FakeAuthNotifier(testUser)),
        residentLinkProvider.overrideWith((ref) => FakeResidentLinkNotifier()),
        residentInvoiceProvider.overrideWith((ref) => [testInvoice]),
        residentIssueProvider.overrideWith((ref) => <IssueModel>[]),
        announcementsStreamProvider.overrideWith((ref) => Stream.value(<AnnouncementModel>[])),
        unreadNotificationsCountProvider.overrideWith((ref) => 0),
        residentApartmentsProvider.overrideWith((ref) => []),
        activeServiceInterruptionsProvider.overrideWith(
          (ref, building) async => [
            EquipmentMaintenanceTaskModel(
              id: 'task-maint-1',
              equipmentId: 'eq-1',
              equipmentName: 'Thang máy khách P1',
              title: 'Bảo dưỡng định kỳ thang máy',
              scheduledStart: DateTime(2026, 12, 1, 8, 0),
              scheduledEnd: DateTime(2026, 12, 1, 11, 0),
              status: 'in_progress',
              affectsService: true,
            ),
          ],
        ),
      ],
      child: const MaterialApp(
        home: ResidentHomeScreen(),
      ),
    );
  }

  testWidgets('U1: ResidentHomeScreen satisfies 5-tier vertical hierarchy', (tester) async {
    tester.view.physicalSize = const Size(390, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    await tester.pumpWidget(createWidgetUnderTest());
    await tester.pumpAndSettle();

    // 01 Đầu trang
    expect(find.text('Xin chào,'), findsOneWidget);
    expect(find.text('Nguyễn Văn A'), findsOneWidget);

    // 02 Ưu tiên: Hóa đơn
    final invoiceTitleFinder = find.text('Tổng quan hóa đơn');
    expect(invoiceTitleFinder, findsOneWidget);

    // 03 Cần quan tâm: Cảnh báo gián đoạn dịch vụ
    final interruptionFinder = find.byType(EquipmentInterruptionBanner);
    expect(interruptionFinder, findsOneWidget);

    // 04 Thao tác: 4 nút (Hóa đơn, Báo sự cố, Hotline, Cẩm nang)
    final quickPayFinder = find.descendant(
      of: find.byType(ResidentHomeQuickActionsRow),
      matching: find.text('Hóa đơn'),
    );
    final quickReportFinder = find.text('Báo sự cố');
    expect(quickPayFinder, findsOneWidget);
    expect(quickReportFinder, findsOneWidget);

    // 05 Dịch vụ: Dịch vụ & Tiện ích
    final servicesTitleFinder = find.text('Dịch vụ & Tiện ích');
    expect(servicesTitleFinder, findsOneWidget);

    // Check vertical order (dy position):
    // Header is on top
    // Kiến trúc 2026 "chú ý trước, điều hướng sau": cảnh báo gián đoạn nằm trên cùng
    final dyInvoice = tester.getTopLeft(invoiceTitleFinder).dy;
    final dyInterruption = tester.getTopLeft(interruptionFinder).dy;
    final dyQuickActions = tester.getTopLeft(quickPayFinder).dy;
    final dyServices = tester.getTopLeft(servicesTitleFinder).dy;

    expect(dyInterruption, lessThan(dyInvoice), reason: 'Cảnh báo gián đoạn phải đặt trên tổng quan hóa đơn');
    expect(dyInvoice, lessThan(dyQuickActions), reason: 'Tổng quan hóa đơn phải đặt trên thao tác nhanh');
    expect(dyQuickActions, lessThan(dyServices), reason: 'Thao tác nhanh phải đặt trên dịch vụ & tiện ích');
  });
}
