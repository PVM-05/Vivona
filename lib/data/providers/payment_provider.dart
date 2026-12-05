import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../core/supabase_config.dart';
import '../models/building_payment_config_model.dart';
import '../models/payment_transaction_model.dart';
import '../services/payment_service.dart';
import 'resident_invoice_provider.dart';
import 'amenity_booking_provider.dart';
import 'auth_provider.dart';
import 'building_provider.dart';
import 'management_provider.dart';
import 'resident_apartment_provider.dart';

final paymentServiceProvider = Provider<PaymentService>((ref) {
  return const PaymentService();
});

/// Provider nạp cấu hình tài khoản ngân hàng & SePay theo tòa nhà
final buildingPaymentConfigProvider = FutureProvider.family<BuildingPaymentConfigModel?, String>((ref, buildingId) async {
  final service = ref.watch(paymentServiceProvider);
  return service.fetchBuildingPaymentConfig(buildingId);
});

/// Bộ điều khiển thanh toán (Orchestration Controller)
/// Đảm nhận gọi PaymentService và quản lý invalidation cache cho toàn bộ app
class PaymentController {
  final Ref _ref;
  final PaymentService _service;

  PaymentController(this._ref, this._service);

  Future<PaymentResult> pay({
    required PaymentType type,
    required String referenceId,
    String paymentMethod = 'bank_transfer',
    String outcome = 'PENDING',
  }) async {
    final result = await _service.pay(
      type: type,
      referenceId: referenceId,
      paymentMethod: paymentMethod,
      outcome: outcome,
    );

    // Khi thanh toán thành công, tự động làm mới toàn bộ provider liên quan
    if (result.success) {
      if (type == PaymentType.invoice) {
        _ref.invalidate(residentInvoiceProvider);
        _ref.invalidate(residentInvoiceDetailProvider(referenceId));
        _ref.invalidate(invoicesProvider);
      } else {
        _ref.invalidate(myAmenityBookingsProvider);
      }
      _ref.invalidate(paymentTransactionsProvider);
    }

    return result;
  }
}

final paymentControllerProvider = Provider<PaymentController>((ref) {
  return PaymentController(ref, ref.watch(paymentServiceProvider));
});

/// Stream Realtime lắng nghe giao dịch mới (phụ thuộc phiên đăng nhập để chống rò rỉ cache)
final _paymentTransactionsStreamProvider = StreamProvider<List<Map<String, dynamic>>>((ref) {
  final authUser = ref.watch(authProvider).valueOrNull;
  final userId = authUser?.id ?? (SupabaseConfig.isConfigured ? SupabaseConfig.client.auth.currentUser?.id : null);
  if (userId == null) {
    return const Stream.empty();
  }
  if (authUser != null && authUser.isManagement) {
    final controller = StreamController<List<Map<String, dynamic>>>();
    Timer? debounceTimer;
    RealtimeChannel? channel;
    var isDisposed = false;

    controller.add(const []);

    try {
      final instanceSuffix = DateTime.now().microsecondsSinceEpoch;
      channel = SupabaseConfig.client
          .channel('mgmt_payment_txns_$instanceSuffix')
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'payment_transactions',
            callback: (_) {
              if (isDisposed) return;
              debounceTimer?.cancel();
              debounceTimer = Timer(const Duration(milliseconds: 750), () {
                if (!isDisposed && !controller.isClosed) {
                  controller.add([
                    {'updated_at': DateTime.now().toIso8601String()},
                  ]);
                }
              });
            },
          )
          .subscribe();
    } catch (_) {}

    ref.onDispose(() {
      isDisposed = true;
      debounceTimer?.cancel();
      if (channel != null) {
        try {
          SupabaseConfig.client.removeChannel(channel);
        } catch (_) {}
      }
      controller.close();
    });

    return controller.stream;
  }
  return SupabaseConfig.client
      .from('payment_transactions')
      .stream(primaryKey: ['id'])
      .eq('user_id', userId)
      .order('created_at', ascending: false)
      .limit(100);
});

/// Provider tải danh sách lịch sử giao dịch (Hóa đơn & Dịch vụ gom chung, lọc theo ngữ cảnh căn hộ / tòa nhà)
final paymentTransactionsProvider = FutureProvider<List<PaymentTransactionModel>>((ref) async {
  final authUser = ref.watch(authProvider).valueOrNull;
  ref.watch(_paymentTransactionsStreamProvider);

  final userId = authUser?.id ?? (SupabaseConfig.isConfigured ? SupabaseConfig.client.auth.currentUser?.id : null);
  if (userId == null) return [];

  if (authUser != null && !authUser.isManagement) {
    final selectedAptId = ref.watch(selectedApartmentIdProvider);
    var query = SupabaseConfig.client.from('payment_transactions').select();
    if (selectedAptId != null && selectedAptId.isNotEmpty) {
      query = query.eq('apartment_id', selectedAptId);
    }
    final response = await query
        .order('created_at', ascending: false)
        .range(0, 99);
    return (response as List)
        .map((item) => PaymentTransactionModel.fromJson(item as Map<String, dynamic>))
        .toList();
  }

  // Luồng Ban Quản Lý / Kế toán: lọc theo building_id (bao gồm cả giao dịch UNMATCHED chưa gắn căn hộ)
  final activeBuildingId = ref.watch(activeBuildingIdProvider);
  final hasBuilding = activeBuildingId.isNotEmpty;
  if (!hasBuilding) {
    final response = await SupabaseConfig.client
        .from('payment_transactions')
        .select('*, apartments(building_id)')
        .order('created_at', ascending: false)
        .range(0, 299);
    return (response as List)
        .map((item) => PaymentTransactionModel.fromJson(Map<String, dynamic>.from(item as Map)))
        .toList();
  }

  final results = await Future.wait([
    SupabaseConfig.client
        .from('payment_transactions')
        .select('*, apartments(building_id)')
        .eq('building_id', activeBuildingId)
        .order('created_at', ascending: false)
        .range(0, 299),
    SupabaseConfig.client
        .from('payment_transactions')
        .select('*, apartments!inner(building_id)')
        .isFilter('building_id', null)
        .eq('apartments.building_id', activeBuildingId)
        .order('created_at', ascending: false)
        .range(0, 99),
  ]);

  final mergedById = <String, PaymentTransactionModel>{};
  for (final list in results) {
    for (final item in (list as List)) {
      final model = PaymentTransactionModel.fromJson(
        Map<String, dynamic>.from(item as Map),
      );
      mergedById[model.id] = model;
    }
  }
  final merged = mergedById.values.toList()
    ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  return merged;
});
