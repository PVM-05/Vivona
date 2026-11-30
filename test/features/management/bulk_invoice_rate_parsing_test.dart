import 'package:flutter_test/flutter_test.dart';
import 'package:vivona/features/management/widgets/bulk_invoice_dialog.dart';

void main() {
  group('BulkInvoiceDialog.parseVndRate Tests', () {
    test('parses Vietnamese thousand separators without 1000x underbilling', () {
      expect(BulkInvoiceDialog.parseVndRate('16.500', 16500), 16500);
      expect(BulkInvoiceDialog.parseVndRate('3,500', 3500), 3500);
      expect(BulkInvoiceDialog.parseVndRate('18 000', 18000), 18000);
      expect(BulkInvoiceDialog.parseVndRate('16500', 16500), 16500);
      expect(BulkInvoiceDialog.parseVndRate('', 16500), 16500);
      expect(BulkInvoiceDialog.parseVndRate('abc', 3500), 3500);
    });
  });
}
