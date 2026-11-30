import 'package:flutter_test/flutter_test.dart';
import 'package:vivona/core/router/route_names.dart';
import 'package:vivona/core/services/push_notification_service.dart';
import 'package:vivona/data/models/accounting_workstation_model.dart';
import 'package:vivona/data/models/notification_model.dart';
import 'package:vivona/data/repositories/notification_repository.dart';

void main() {
  group('Phase 1 Regression Tests - Notification Routing, Filter Reset & Status Mapping', () {
    test('resolveRouteFromNotification handles all 8 SQL notification types without self-push loop', () {
      final service = PushNotificationService(NotificationRepository());
      const invoiceTypes = [
        'invoice_due_soon',
        'invoice_due_today',
        'invoice_overdue',
        'invoice_reminder',
        'payment_reminder',
        'payment_confirmed',
        'payment_success',
        'invoice_paid',
      ];

      for (final type in invoiceTypes) {
        expect(
          service.resolveRouteFromNotification({'type': type}, 'resident'),
          AppRoutes.residentInvoices,
          reason: 'Resident route for $type must go to invoices',
        );
        expect(
          service.resolveRouteFromNotification({'type': type}, 'accountant'),
          AppRoutes.managementInvoices,
          reason: 'Management route for $type must go to management invoices',
        );
      }

      expect(
        service.resolveRouteFromNotification({'type': 'amenity_promoted'}, 'resident'),
        AppRoutes.residentAmenities,
      );
      expect(
        service.resolveRouteFromNotification({'type': 'announcement'}, 'resident'),
        AppRoutes.residentHome,
      );
    });

    test('NotificationModel recognizes all invoice/payment reminder types', () {
      for (final type in [
        'invoice_reminder',
        'payment_reminder',
        'payment_confirmed',
        'payment_success',
        'invoice_paid',
      ]) {
        final model = NotificationModel(
          id: 'n-$type',
          userId: 'u-1',
          title: 'Thông báo',
          body: 'Nội dung',
          type: type,
          createdAt: DateTime(2026, 11, 30),
        );
        expect(model.isInvoiceReminder, isTrue);
        expect(model.typeDisplayName, 'Hóa đơn');
      }
    });

    test('AccountingWorkstationFilter supports clearing period and status back to null', () {
      const initial = AccountingWorkstationFilter(
        searchQuery: 'A0110',
        period: '11/2026',
        status: 'overdue',
      );
      final cleared = initial.copyWith(clearPeriod: true, clearStatus: true);
      expect(cleared.searchQuery, 'A0110');
      expect(cleared.period, isNull);
      expect(cleared.status, isNull);
    });

    test('InvoiceTableRowItem maps pending_confirmation and pending cleanly', () {
      expect(
        InvoiceTableRowItem.mapStatusToDisplay('pending_confirmation'),
        'Chờ xác nhận',
      );
      expect(
        InvoiceTableRowItem.mapStatusToDisplay('pending'),
        'Chờ thanh toán',
      );
    });
  });
}
