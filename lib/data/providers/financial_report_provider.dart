import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/financial_aging_report_model.dart';
import 'accounting_providers.dart';
import 'building_provider.dart';

/// Bộ lọc cho Báo cáo tài chính & Tuổi nợ
class FinancialReportFilter {
  final String? period;
  final String? buildingId;
  final String? bucketFilter; // null hoặc 'all', '0_30', '31_60', '61_90', 'over_90'

  const FinancialReportFilter({
    this.period,
    this.buildingId,
    this.bucketFilter,
  });

  FinancialReportFilter copyWith({
    String? period,
    String? buildingId,
    String? bucketFilter,
    bool clearPeriod = false,
    bool clearBuildingId = false,
    bool clearBucketFilter = false,
  }) {
    return FinancialReportFilter(
      period: clearPeriod ? null : (period ?? this.period),
      buildingId: clearBuildingId ? null : (buildingId ?? this.buildingId),
      bucketFilter: clearBucketFilter ? null : (bucketFilter ?? this.bucketFilter),
    );
  }
}

final financialReportFilterProvider = StateProvider<FinancialReportFilter>((ref) {
  return const FinancialReportFilter();
});

/// Provider tải báo cáo tài chính từ repository
final financialAgingReportProvider = FutureProvider<FinancialAgingReportModel>((ref) async {
  final repo = ref.watch(accountingRepositoryProvider);
  final filter = ref.watch(financialReportFilterProvider);
  final effectiveBuildingId = filter.buildingId ?? ref.watch(effectiveBuildingIdProvider);

  return repo.fetchAgingReport(
    buildingId: effectiveBuildingId,
    period: filter.period,
  );
});

/// Provider lọc danh sách căn hộ nợ đọng theo xô nợ được chọn
final filteredDebtorsProvider = Provider<List<DebtorApartmentModel>>((ref) {
  final reportAsync = ref.watch(financialAgingReportProvider);
  final filter = ref.watch(financialReportFilterProvider);

  return reportAsync.when(
    data: (report) {
      final bucket = filter.bucketFilter;
      if (bucket == null || bucket.isEmpty || bucket == 'all') {
        return report.debtors;
      }
      return report.debtors.where((d) => d.riskLevel == bucket).toList();
    },
    loading: () => [],
    error: (_, _) => [],
  );
});

