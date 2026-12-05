import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/supabase_config.dart';
import 'building_provider.dart';

/// Sentinel dùng cho [rawInvoicesStream] mặc định để chuyển tải Dashboard KPI sang
/// PostgreSQL RPC (`get_building_dashboard_kpis`), đồng thời giữ tương thích 100%
/// với các unit test override [rawInvoicesStream].
final List<Map<String, dynamic>> _useServerKpiSentinel =
    List<Map<String, dynamic>>.unmodifiable(const <Map<String, dynamic>>[]);

/// Dữ liệu KPI tổng hợp phía server từ RPC `get_building_dashboard_kpis`.
class BuildingDashboardKpis {
  final String? buildingId;
  final String currentPeriod;
  final int totalApartments;
  final int emptyApartments;
  final int occupiedApartments;
  final int totalResidents;
  final int pendingIssuesCount;
  final int inProgressIssuesCount;
  final int pendingLinkRequestsCount;
  final int pendingConfirmationInvoicesCount;
  final int pendingMeterReadingsCount;
  final int pendingAnomalyReadingsCount;
  final int pendingVehiclesCount;
  final double financialTotalExpected;
  final double financialTotalCollected;
  final double financialTotalUnpaid;
  final int financialPaidCount;
  final int financialUnpaidCount;
  final int financialOverdueCount;
  final int financialPendingConfirmationCount;
  final List<MonthlyRevenueItem> revenueTrend;

  const BuildingDashboardKpis({
    this.buildingId,
    required this.currentPeriod,
    required this.totalApartments,
    required this.emptyApartments,
    required this.occupiedApartments,
    required this.totalResidents,
    required this.pendingIssuesCount,
    required this.inProgressIssuesCount,
    required this.pendingLinkRequestsCount,
    required this.pendingConfirmationInvoicesCount,
    required this.pendingMeterReadingsCount,
    required this.pendingAnomalyReadingsCount,
    required this.pendingVehiclesCount,
    required this.financialTotalExpected,
    required this.financialTotalCollected,
    required this.financialTotalUnpaid,
    required this.financialPaidCount,
    required this.financialUnpaidCount,
    required this.financialOverdueCount,
    required this.financialPendingConfirmationCount,
    required this.revenueTrend,
  });

  factory BuildingDashboardKpis.empty([String? buildingId]) {
    final now = DateTime.now();
    final curPeriod = '${now.month.toString().padLeft(2, '0')}/${now.year}';
    return BuildingDashboardKpis(
      buildingId: buildingId,
      currentPeriod: curPeriod,
      totalApartments: 0,
      emptyApartments: 0,
      occupiedApartments: 0,
      totalResidents: 0,
      pendingIssuesCount: 0,
      inProgressIssuesCount: 0,
      pendingLinkRequestsCount: 0,
      pendingConfirmationInvoicesCount: 0,
      pendingMeterReadingsCount: 0,
      pendingAnomalyReadingsCount: 0,
      pendingVehiclesCount: 0,
      financialTotalExpected: 0,
      financialTotalCollected: 0,
      financialTotalUnpaid: 0,
      financialPaidCount: 0,
      financialUnpaidCount: 0,
      financialOverdueCount: 0,
      financialPendingConfirmationCount: 0,
      revenueTrend: const [],
    );
  }

  factory BuildingDashboardKpis.fromJson(Map<String, dynamic> json) {
    final fs = (json['financial_stats'] is Map)
        ? Map<String, dynamic>.from(json['financial_stats'] as Map)
        : const <String, dynamic>{};
    final trendRaw = (json['revenue_trend'] as List?) ?? const [];

    final trend = trendRaw.whereType<Map>().map((raw) {
      final map = Map<String, dynamic>.from(raw);
      final period = (map['period'] ?? '').toString();
      final parts = period.split('/');
      final monthNum = parts.isNotEmpty ? (int.tryParse(parts.first) ?? 0) : 0;
      final shortLabel = monthNum > 0 ? 'T$monthNum' : period;
      return MonthlyRevenueItem(
        period: period,
        shortLabel: shortLabel,
        paidAmount: (map['collected'] as num?)?.toDouble() ?? 0.0,
        unpaidAmount: (map['unpaid'] as num?)?.toDouble() ?? 0.0,
      );
    }).toList();

    return BuildingDashboardKpis(
      buildingId: json['building_id']?.toString(),
      currentPeriod: (json['current_period'] ?? '').toString(),
      totalApartments: (json['total_apartments'] as num?)?.toInt() ?? 0,
      emptyApartments: (json['empty_apartments'] as num?)?.toInt() ?? 0,
      occupiedApartments: (json['occupied_apartments'] as num?)?.toInt() ?? 0,
      totalResidents: (json['total_residents'] as num?)?.toInt() ?? 0,
      pendingIssuesCount: (json['pending_issues_count'] as num?)?.toInt() ?? 0,
      inProgressIssuesCount:
          (json['in_progress_issues_count'] as num?)?.toInt() ?? 0,
      pendingLinkRequestsCount:
          (json['pending_link_requests_count'] as num?)?.toInt() ?? 0,
      pendingConfirmationInvoicesCount:
          (json['pending_confirmation_invoices_count'] as num?)?.toInt() ?? 0,
      pendingMeterReadingsCount:
          (json['pending_meter_readings_count'] as num?)?.toInt() ?? 0,
      pendingAnomalyReadingsCount:
          (json['pending_anomaly_readings_count'] as num?)?.toInt() ?? 0,
      pendingVehiclesCount:
          (json['pending_vehicles_count'] as num?)?.toInt() ?? 0,
      financialTotalExpected:
          (fs['total_expected'] as num?)?.toDouble() ?? 0.0,
      financialTotalCollected:
          (fs['total_collected'] as num?)?.toDouble() ?? 0.0,
      financialTotalUnpaid: (fs['total_unpaid'] as num?)?.toDouble() ?? 0.0,
      financialPaidCount: (fs['paid_count'] as num?)?.toInt() ?? 0,
      financialUnpaidCount: (fs['unpaid_count'] as num?)?.toInt() ?? 0,
      financialOverdueCount: (fs['overdue_count'] as num?)?.toInt() ?? 0,
      financialPendingConfirmationCount:
          (fs['pending_confirmation_count'] as num?)?.toInt() ?? 0,
      revenueTrend: trend,
    );
  }

  FinancialStats toFinancialStats() {
    return FinancialStats(
      paidTotal: financialTotalCollected,
      unpaidTotal: financialTotalUnpaid,
      pendingConfirmationTotal: 0.0,
      cancelledTotal: 0.0,
      paidCount: financialPaidCount,
      unpaidCount: financialUnpaidCount + financialOverdueCount,
      pendingConfirmationCount: financialPendingConfirmationCount,
      cancelledCount: 0,
    );
  }
}

/// StreamProvider trung tâm nạp toàn bộ KPI Dashboard bằng 1 RPC duy nhất
/// và tự làm mới qua 1 kênh Realtime duy nhất có debounce 750ms.
final buildingDashboardKpisProvider =
    StreamProvider<BuildingDashboardKpis>((ref) {
  final activeBuildingId = ref.watch(activeBuildingIdProvider);
  final controller = StreamController<BuildingDashboardKpis>();
  Timer? debounceTimer;
  RealtimeChannel? channel;
  var isDisposed = false;
  var lastData = BuildingDashboardKpis.empty(
    activeBuildingId.isEmpty ? null : activeBuildingId,
  );

  Future<void> fetchKpis({bool emitFallbackOnError = true}) async {
    if (isDisposed) return;
    if (!SupabaseConfig.isReady) {
      if (emitFallbackOnError && !controller.isClosed) {
        controller.add(lastData);
      }
      return;
    }
    try {
      final res = await SupabaseConfig.client.rpc(
        'get_building_dashboard_kpis',
        params: {
          'p_building_id': activeBuildingId.isEmpty ? null : activeBuildingId,
        },
      );
      if (isDisposed) return;
      if (res is Map) {
        lastData = BuildingDashboardKpis.fromJson(
          Map<String, dynamic>.from(res),
        );
      }
      if (!controller.isClosed) {
        controller.add(lastData);
      }
    } catch (e) {
      debugPrint('[DashboardKPIs] Lỗi gọi RPC get_building_dashboard_kpis: $e');
      if (emitFallbackOnError && !controller.isClosed) {
        controller.add(lastData);
      }
    }
  }

  void scheduleRefresh([PostgresChangePayload? _]) {
    if (isDisposed) return;
    debounceTimer?.cancel();
    debounceTimer = Timer(const Duration(milliseconds: 750), () {
      fetchKpis(emitFallbackOnError: false);
    });
  }

  fetchKpis(emitFallbackOnError: true);

  if (SupabaseConfig.isReady) {
    try {
      final suffix = activeBuildingId.isEmpty ? 'all' : activeBuildingId;
      final instanceSuffix = DateTime.now().microsecondsSinceEpoch;
      channel = SupabaseConfig.client
          .channel('dashboard_kpis_${suffix}_$instanceSuffix')
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'apartments',
            callback: scheduleRefresh,
          )
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'invoices',
            callback: scheduleRefresh,
          )
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'issue_reports',
            callback: scheduleRefresh,
          )
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'apartment_link_requests',
            callback: scheduleRefresh,
          )
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'residents_apartments',
            callback: scheduleRefresh,
          )
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'meter_reading_submissions',
            callback: scheduleRefresh,
          )
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'vehicles',
            callback: scheduleRefresh,
          )
          .subscribe();
    } catch (e) {
      debugPrint('[DashboardKPIs] Lỗi đăng ký kênh Realtime KPIs: $e');
    }
  }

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
});

/// Helper tạo Stream có khả năng chịu lỗi (resilient):
/// 1. Tải nhanh dữ liệu ban đầu qua HTTP để hiển thị ngay lập tức (không chờ handshake WebSocket).
/// 2. Lắng nghe thay đổi Realtime qua WebSocket stream.
/// 3. Nếu gặp sự cố Realtime (RealtimeSubscribeException code 1002, rớt mạng tạm thời):
///    Tự động bắt lỗi, giữ nguyên dữ liệu đã nạp (hoặc fallback HTTP) thay vì vỡ UI hoặc quăng ngoại lệ ra ngoài.
Stream<List<Map<String, dynamic>>> createResilientTableStream({
  required Future<List<Map<String, dynamic>>> Function() httpFetch,
  required Stream<List<Map<String, dynamic>>> Function() realtimeStream,
  String debugLabel = 'Stream',
}) async* {
  List<Map<String, dynamic>> lastData = [];
  try {
    lastData = await httpFetch();
    yield lastData;
  } catch (e) {
    debugPrint('[$debugLabel] Lỗi tải dữ liệu ban đầu qua HTTP: $e');
  }

  try {
    final stream = realtimeStream();
    await for (final data in stream) {
      lastData = data;
      yield data;
    }
  } catch (e) {
    debugPrint('[$debugLabel] Bắt ngoại lệ Realtime ($e). Kích hoạt cơ chế chịu lỗi tự động.');
    if (lastData.isNotEmpty) {
      yield lastData;
    } else {
      try {
        final fallback = await httpFetch();
        yield fallback;
      } catch (httpErr) {
        rethrow;
      }
    }
  }
}

final pendingIssuesCountProvider = StreamProvider<int>((ref) async* {
  final kpis = await ref.watch(buildingDashboardKpisProvider.future);
  yield kpis.pendingIssuesCount;
});

final pendingLinkRequestsCountProvider = StreamProvider<int>((ref) async* {
  final kpis = await ref.watch(buildingDashboardKpisProvider.future);
  yield kpis.pendingLinkRequestsCount;
});

/// Đánh dấu các stream mặc định sử dụng KPI tổng hợp phía server
final Expando<bool> _serverKpiStreamTag = Expando<bool>();

/// Shared Stream cho bảng invoices: phát sentinel [_useServerKpiSentinel] theo mặc định
/// bằng `Stream.multi` để mọi subscriber đến sau vẫn nhận sự kiện, đồng thời giữ tương thích 100% khi unit test override.
final rawInvoicesStream = Provider<Stream<List<Map<String, dynamic>>>>((ref) {
  ref.watch(activeBuildingIdProvider);
  final stream = Stream<List<Map<String, dynamic>>>.multi((controller) {
    controller.add(_useServerKpiSentinel);
    controller.close();
  });
  _serverKpiStreamTag[stream] = true;
  return stream;
});

final rawInvoicesStreamProvider = StreamProvider<List<Map<String, dynamic>>>((ref) {
  return ref.watch(rawInvoicesStream);
});

final pendingConfirmationInvoicesProvider = StreamProvider<int>((ref) async* {
  final stream = ref.watch(rawInvoicesStream);
  if (_serverKpiStreamTag[stream] == true) {
    final kpis = await ref.watch(buildingDashboardKpisProvider.future);
    yield kpis.pendingConfirmationInvoicesCount;
    return;
  }
  await for (final list in stream) {
    if (identical(list, _useServerKpiSentinel)) {
      final kpis = await ref.read(buildingDashboardKpisProvider.future);
      yield kpis.pendingConfirmationInvoicesCount;
      return;
    }
    yield list
        .where((inv) =>
            inv['status'] == 'pending_confirmation' ||
            inv['status'] == 'under_review')
        .length;
  }
});

final unpaidInvoicesTotalProvider = Provider<AsyncValue<double>>((ref) {
  // Thống nhất với financialStatsProvider: tính tất cả hóa đơn còn phải thu (unpaid + pending_confirmation)
  return ref.watch(financialStatsProvider).whenData((stats) => stats.unpaidTotal + stats.pendingConfirmationTotal);
});

final apartmentsStreamProvider = StreamProvider<List<Map<String, dynamic>>>((ref) {
  final activeBuildingId = ref.watch(activeBuildingIdProvider);
  final controller = StreamController<List<Map<String, dynamic>>>();
  Timer? debounceTimer;
  RealtimeChannel? channel;
  var isDisposed = false;
  List<Map<String, dynamic>> lastData = const [];

  Future<void> fetchApartments({bool emitEmptyOnError = true}) async {
    if (isDisposed) return;
    try {
      dynamic query = SupabaseConfig.client
          .from('apartments')
          .select('id, code, area, is_empty, building_code, floor_number, building_id');
      if (activeBuildingId.isNotEmpty) {
        query = query.eq('building_id', activeBuildingId);
      }
      final res = await query.order('code', ascending: true).range(0, 1999);
      if (isDisposed) return;
      lastData = List<Map<String, dynamic>>.from(res as List);
      if (!controller.isClosed) {
        controller.add(lastData);
      }
    } catch (e) {
      debugPrint('[Apartments] Lỗi tải danh sách căn hộ: $e');
      if (emitEmptyOnError && !controller.isClosed) {
        controller.add(lastData);
      }
    }
  }

  void scheduleRefresh([PostgresChangePayload? _]) {
    if (isDisposed) return;
    debounceTimer?.cancel();
    debounceTimer = Timer(const Duration(milliseconds: 750), () {
      fetchApartments(emitEmptyOnError: false);
    });
  }

  fetchApartments(emitEmptyOnError: true);

  try {
    final suffix = activeBuildingId.isEmpty ? 'all' : activeBuildingId;
    final instanceSuffix = DateTime.now().microsecondsSinceEpoch;
    channel = SupabaseConfig.client
        .channel('apartments_stream_${suffix}_$instanceSuffix')
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'apartments',
          filter: activeBuildingId.isNotEmpty
              ? PostgresChangeFilter(
                  type: PostgresChangeFilterType.eq,
                  column: 'building_id',
                  value: activeBuildingId,
                )
              : null,
          callback: scheduleRefresh,
        )
        .subscribe();
  } catch (e) {
    debugPrint('[Apartments] Lỗi đăng ký kênh Realtime căn hộ: $e');
  }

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
});

final totalApartmentsProvider = Provider<AsyncValue<int>>((ref) {
  return ref.watch(apartmentsStreamProvider).whenData((list) => list.length);
});

final totalResidentsProvider = StreamProvider<int>((ref) async* {
  final kpis = await ref.watch(buildingDashboardKpisProvider.future);
  yield kpis.totalResidents;
});

final occupancyRateProvider = Provider<AsyncValue<double>>((ref) {
  return ref.watch(apartmentsStreamProvider).whenData((apartments) {
    if (apartments.isEmpty) return 0.0;
    final occupied = apartments.where((a) => a['is_empty'] == false).length;
    return occupied / apartments.length;
  });
});

final emptyApartmentsProvider = Provider<AsyncValue<int>>((ref) {
  return ref.watch(apartmentsStreamProvider).whenData((apartments) {
    return apartments.where((a) => a['is_empty'] == true).length;
  });
});

class FinancialStats {
  final double paidTotal;
  final double unpaidTotal;
  final double pendingConfirmationTotal;
  final double cancelledTotal;
  final int paidCount;
  final int unpaidCount;
  final int pendingConfirmationCount;
  final int cancelledCount;

  FinancialStats({
    required this.paidTotal,
    required this.unpaidTotal,
    this.pendingConfirmationTotal = 0.0,
    this.cancelledTotal = 0.0,
    required this.paidCount,
    required this.unpaidCount,
    this.pendingConfirmationCount = 0,
    this.cancelledCount = 0,
  });

  /// Tổng tiền phát hành hợp lệ cần thu (loại trừ đã hủy)
  double get totalBilled => paidTotal + unpaidTotal + pendingConfirmationTotal;

  /// Doanh thu thực tế đã thu
  double get actualRevenue => paidTotal;

  /// Giữ tương thích ngược với getter cũ
  double get totalRevenue => totalBilled;

  /// Tỷ lệ thu tiền thực tế
  double get collectionRate => totalBilled > 0 ? (paidTotal / totalBilled) : 0.0;
}

DateTime? _parsePeriodDate(String? raw) {
  final p = raw?.trim();
  if (p == null || p.isEmpty) return null;
  if (p.contains('/')) {
    final parts = p.split('/');
    if (parts.length == 2) {
      final m = int.tryParse(parts[0]);
      final y = int.tryParse(parts[1]);
      if (m != null && y != null) return DateTime(y, m);
    }
  } else if (p.contains('-')) {
    final parts = p.split('-');
    if (parts.length == 2) {
      final y = int.tryParse(parts[0]);
      final m = int.tryParse(parts[1]);
      if (m != null && y != null) return DateTime(y, m);
    }
  }
  return null;
}

FinancialStats _computeLocalFinancialStats(List<Map<String, dynamic>> invoices) {
  // Đếm số căn hộ duy nhất đã đóng / chưa đóng trong kỳ hiện tại (hỗ trợ cả MM/YYYY và YYYY-MM)
  final now = DateTime.now();
  final curMm = now.month.toString().padLeft(2, '0');
  final curPeriodSlash = '$curMm/${now.year}';
  final curSingleSlash = '${now.month}/${now.year}';
  final curPeriodDash = '${now.year}-$curMm';
  final curSingleDash = '${now.year}-${now.month}';

  var currentInvoices = invoices.where((inv) {
    final p = (inv['period'] as String?)?.trim();
    return p == curPeriodSlash ||
        p == curSingleSlash ||
        p == curPeriodDash ||
        p == curSingleDash;
  }).toList();

  // Nếu kỳ hiện tại chưa lập hóa đơn, lấy kỳ gần nhất có dữ liệu theo ngày tháng
  if (currentInvoices.isEmpty && invoices.isNotEmpty) {
    DateTime? latestDate;
    for (final inv in invoices) {
      final dt = _parsePeriodDate(inv['period'] as String?);
      if (dt != null && (latestDate == null || dt.isAfter(latestDate))) {
        latestDate = dt;
      }
    }
    if (latestDate != null) {
      currentInvoices = invoices.where((inv) {
        final dt = _parsePeriodDate(inv['period'] as String?);
        return dt != null && dt.year == latestDate!.year && dt.month == latestDate.month;
      }).toList();
    } else {
      currentInvoices = invoices;
    }
  }

  double paid = 0.0;
  double unpaid = 0.0;
  double pendingConfirmation = 0.0;
  double cancelled = 0.0;

  final paidApartments = <String>{};
  final unpaidApartments = <String>{};
  final pendingConfirmationApartments = <String>{};
  final cancelledApartments = <String>{};

  for (var inv in currentInvoices) {
    final amt = (inv['total_amount'] as num?)?.toDouble() ?? 0.0;
    final aptId = inv['apartment_id'] as String? ?? inv['id'] as String;
    final status = (inv['status'] as String?)?.toLowerCase();

    if (status == 'paid') {
      paid += amt;
      paidApartments.add(aptId);
    } else if (status == 'pending_confirmation' || status == 'under_review') {
      pendingConfirmation += amt;
      pendingConfirmationApartments.add(aptId);
    } else if (status == 'cancelled' || status == 'void') {
      cancelled += amt;
      cancelledApartments.add(aptId);
    } else if (status == 'unpaid' || status == 'overdue' || status == 'pending') {
      unpaid += amt;
      unpaidApartments.add(aptId);
    }
  }

  return FinancialStats(
    paidTotal: paid,
    unpaidTotal: unpaid,
    pendingConfirmationTotal: pendingConfirmation,
    cancelledTotal: cancelled,
    paidCount: paidApartments.length,
    unpaidCount: unpaidApartments.length,
    pendingConfirmationCount: pendingConfirmationApartments.length,
    cancelledCount: cancelledApartments.length,
  );
}

final financialStatsProvider = StreamProvider<FinancialStats>((ref) async* {
  final stream = ref.watch(rawInvoicesStream);
  if (_serverKpiStreamTag[stream] == true) {
    final kpis = await ref.watch(buildingDashboardKpisProvider.future);
    yield kpis.toFinancialStats();
    return;
  }
  await for (final invoices in stream) {
    if (identical(invoices, _useServerKpiSentinel)) {
      final kpis = await ref.read(buildingDashboardKpisProvider.future);
      yield kpis.toFinancialStats();
      return;
    }
    yield _computeLocalFinancialStats(invoices);
  }
});

class MonthlyRevenueItem {
  final String period; // e.g. "09/2026"
  final String shortLabel; // e.g. "T9"
  final double paidAmount;
  final double unpaidAmount;

  MonthlyRevenueItem({
    required this.period,
    required this.shortLabel,
    required this.paidAmount,
    required this.unpaidAmount,
  });

  double get totalAmount => paidAmount + unpaidAmount;
  double get collectionRate => totalAmount > 0 ? (paidAmount / totalAmount) : 0.0;
}

List<MonthlyRevenueItem> _computeLocalMonthlyRevenueTrend(
  List<Map<String, dynamic>> invoices,
) {
  final now = DateTime.now();
  final List<DateTime> months = [];
  for (int i = 5; i >= 0; i--) {
    int year = now.year;
    int month = now.month - i;
    while (month <= 0) {
      month += 12;
      year -= 1;
    }
    months.add(DateTime(year, month, 1));
  }

  final List<MonthlyRevenueItem> items = [];

  for (final m in months) {
    final mm = m.month.toString().padLeft(2, '0');
    final mSingle = m.month.toString();
    final yyyy = m.year.toString();
    final periodKey1 = '$mm/$yyyy';
    final periodKey2 = '$mSingle/$yyyy';
    final periodKey3 = '$yyyy-$mm';
    final periodKey4 = '$yyyy-$mSingle';
    final shortLabel = 'T${m.month}';

    double paid = 0.0;
    double unpaid = 0.0;

    for (final inv in invoices) {
      final invPeriod = (inv['period'] as String?)?.trim() ?? '';
      final amt = (inv['total_amount'] as num?)?.toDouble() ?? 0.0;
      final status = inv['status'];

      bool isMatch = invPeriod == periodKey1 ||
          invPeriod == periodKey2 ||
          invPeriod == periodKey3 ||
          invPeriod == periodKey4;
      // Chỉ fallback sang created_at nếu invPeriod rỗng (không xác định được chu kỳ)
      if (!isMatch && invPeriod.isEmpty && inv['created_at'] != null) {
        final created = DateTime.tryParse(inv['created_at'] as String);
        if (created != null && created.year == m.year && created.month == m.month) {
          isMatch = true;
        }
      }

      if (isMatch) {
        final s = status?.toString().toLowerCase();
        if (s == 'paid') {
          paid += amt;
        } else if (s == 'unpaid' ||
            s == 'overdue' ||
            s == 'pending' ||
            s == 'pending_confirmation' ||
            s == 'under_review') {
          unpaid += amt;
        }
      }
    }

    items.add(MonthlyRevenueItem(
      period: periodKey1,
      shortLabel: shortLabel,
      paidAmount: paid,
      unpaidAmount: unpaid,
    ));
  }

  return items;
}

final monthlyRevenueTrendProvider = StreamProvider<List<MonthlyRevenueItem>>((ref) async* {
  final stream = ref.watch(rawInvoicesStream);
  if (_serverKpiStreamTag[stream] == true) {
    final kpis = await ref.watch(buildingDashboardKpisProvider.future);
    yield kpis.revenueTrend;
    return;
  }
  await for (final invoices in stream) {
    if (identical(invoices, _useServerKpiSentinel)) {
      final kpis = await ref.read(buildingDashboardKpisProvider.future);
      yield kpis.revenueTrend;
      return;
    }
    yield _computeLocalMonthlyRevenueTrend(invoices);
  }
});
