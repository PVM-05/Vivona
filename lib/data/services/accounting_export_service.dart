import 'dart:typed_data';
import 'package:excel/excel.dart';
import 'package:intl/intl.dart';
import '../../core/utils/background_worker.dart';
import '../../core/utils/cross_platform_file_export.dart';
import '../models/invoice_model.dart';

/// Dịch vụ xuất dữ liệu đối soát kế toán và danh sách hóa đơn theo chuẩn Excel (.xlsx)
class AccountingExportService {
  /// Sinh dữ liệu byte file Excel đối soát kế toán
  Uint8List generateExcelBytes({
    required List<InvoiceModel> invoices,
    required String buildingName,
    required String period,
  }) {
    final excel = Excel.createExcel();
    const sheetName = 'Báo cáo đối soát';
    final sheet = excel[sheetName];

    // Xóa sheet mặc định nếu có
    if (excel.sheets.containsKey('Sheet1')) {
      excel.delete('Sheet1');
    }

    final formatDate = DateFormat('dd/MM/yyyy');
    final formatDateTime = DateFormat('dd/MM/yyyy HH:mm');

    // Header bảng tính
    sheet.appendRow([
      TextCellValue('STT'),
      TextCellValue('Mã Căn Hộ'),
      TextCellValue('Tầng'),
      TextCellValue('Diện Tích (m2)'),
      TextCellValue('Kỳ Phí'),
      TextCellValue('Hạn Thanh Toán'),
      TextCellValue('Tổng Tiền (VND)'),
      TextCellValue('Trạng Thái'),
      TextCellValue('Hình Thức Thanh Toán'),
      TextCellValue('Mã Giao Dịch'),
      TextCellValue('Số Biên Lai'),
      TextCellValue('Thời Gian Thu Tiền'),
    ]);

    for (int i = 0; i < invoices.length; i++) {
      final inv = invoices[i];

      String statusText;
      switch (inv.status) {
        case 'paid':
          statusText = 'Đã thanh toán';
          break;
        case 'pending_confirmation':
          statusText = 'Chờ BQL xác nhận';
          break;
        case 'under_review':
          statusText = 'Đang xem xét';
          break;
        case 'overdue':
          statusText = 'Quá hạn';
          break;
        case 'cancelled':
          statusText = 'Đã hủy';
          break;
        case 'unpaid':
        default:
          statusText = 'Chưa thanh toán';
          break;
      }

      String paymentMethodText = '';
      if (inv.paymentMethod != null) {
        final pm = inv.paymentMethod!.toLowerCase();
        if (pm.contains('cash') || pm.contains('tiền mặt')) {
          paymentMethodText = 'Tiền mặt';
        } else if (pm.contains('bank') || pm.contains('transfer') || pm.contains('vietqr')) {
          paymentMethodText = 'Chuyển khoản VietQR';
        } else {
          paymentMethodText = inv.paymentMethod!;
        }
      }

      sheet.appendRow([
        IntCellValue(i + 1),
        TextCellValue(inv.apartment?.code ?? ''),
        IntCellValue(inv.apartment?.floorNumber ?? 1),
        DoubleCellValue(inv.apartment?.area ?? 0.0),
        TextCellValue(inv.period),
        TextCellValue(formatDate.format(inv.dueDate)),
        DoubleCellValue(inv.totalAmount),
        TextCellValue(statusText),
        TextCellValue(paymentMethodText),
        TextCellValue(inv.transactionCode ?? ''),
        TextCellValue(inv.status == 'paid' ? inv.displayReceiptNumber : ''),
        TextCellValue(inv.paidAt != null ? formatDateTime.format(inv.paidAt!) : ''),
      ]);
    }

    final bytes = excel.save();
    return Uint8List.fromList(bytes ?? []);
  }

  /// Sinh dữ liệu byte file Excel trên background isolate (non-blocking UI)
  Future<Uint8List> generateExcelBytesAsync({
    required List<InvoiceModel> invoices,
    required String buildingName,
    required String period,
  }) {
    return runInBackground(
      () => generateExcelBytes(
        invoices: invoices,
        buildingName: buildingName,
        period: period,
      ),
    );
  }

  /// Xuất file Excel và gọi popup chia sẻ / lưu trữ trên thiết bị
  Future<String?> exportAndShare({
    required List<InvoiceModel> invoices,
    required String buildingName,
    required String period,
  }) async {
    final bytes = await generateExcelBytesAsync(
      invoices: invoices,
      buildingName: buildingName,
      period: period,
    );

    final sanitizedPeriod = period.replaceAll('/', '_');
    final fileName =
        'Bao_cao_doi_soat_${sanitizedPeriod}_${DateTime.now().millisecondsSinceEpoch}.xlsx';
    return saveAndShareBytes(
      bytes: bytes,
      fileName: fileName,
      mimeType:
          'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      shareText: 'Báo cáo đối soát kế toán $buildingName - Kỳ $period',
    );
  }
}
