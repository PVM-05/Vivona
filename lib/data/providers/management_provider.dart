import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/supabase_config.dart';
import '../repositories/management_repository.dart';
import '../../../data/models/resident_model.dart';
import '../../../data/models/apartment_model.dart';
import '../../../data/models/invoice_model.dart';
import '../../../data/models/issue_model.dart';
import 'building_provider.dart';

/// Lọc danh sách cư dân theo tòa nhà đang chọn, loại bỏ rò rỉ tài khoản cư dân chưa gán căn hộ
/// của tòa nhà khác sang tòa nhà đang xem.
List<ResidentModel> filterResidentsForBuilding({
  required List<ResidentModel> residents,
  required List<ApartmentModel> buildingApartments,
  required String activeBuildingId,
}) {
  if (activeBuildingId.isEmpty) {
    return residents;
  }
  if (buildingApartments.isEmpty) {
    return const [];
  }
  final hasBuildingApts = buildingApartments.any(
    (a) => a.buildingId != null && a.buildingId!.isNotEmpty,
  );
  if (!hasBuildingApts) {
    return residents;
  }
  final allowedAptIds = buildingApartments.map((a) => a.id).toSet();
  return residents.where((r) {
    if (r.apartments.any((link) => allowedAptIds.contains(link.apartmentId))) {
      return true;
    }
    if (r.apartment != null && allowedAptIds.contains(r.apartment!.id)) {
      return true;
    }
    return false;
  }).toList();
}

final managementRepositoryProvider = Provider((ref) {
  final effectiveBuildingId = ref.watch(effectiveBuildingIdProvider);
  return ManagementRepository(null, effectiveBuildingId);
});

final apartmentsProvider = FutureProvider.autoDispose<List<ApartmentModel>>((ref) async {
  final activeBuildingId = ref.watch(activeBuildingIdProvider);
  final repo = ref.watch(managementRepositoryProvider);
  final list = await repo.fetchApartments();
  final hasBuildingId = list.any((a) => a.buildingId != null && a.buildingId!.isNotEmpty);
  if (!hasBuildingId || activeBuildingId.isEmpty) return list;
  return list.where((a) => a.buildingId == activeBuildingId).toList();
});

final residentsProvider = FutureProvider.autoDispose<List<ResidentModel>>((ref) async {
  final activeBuildingId = ref.watch(activeBuildingIdProvider);
  final repo = ref.watch(managementRepositoryProvider);
  final apts = await ref.watch(apartmentsProvider.future);
  if (activeBuildingId.isNotEmpty && apts.isEmpty) {
    return const [];
  }
  final residents = await repo.fetchResidents();
  return filterResidentsForBuilding(
    residents: residents,
    buildingApartments: apts,
    activeBuildingId: activeBuildingId,
  );
});

final invoicesProvider = FutureProvider.autoDispose<List<InvoiceModel>>((ref) async {
  final activeBuildingId = ref.watch(activeBuildingIdProvider);
  final repo = ref.watch(managementRepositoryProvider);
  final apts = await ref.watch(apartmentsProvider.future);
  if (activeBuildingId.isNotEmpty && apts.isEmpty) {
    return const [];
  }
  final invoices = await repo.fetchInvoices();
  final hasBuildingApts = apts.any((a) => a.buildingId != null && a.buildingId!.isNotEmpty);
  if (!hasBuildingApts) return invoices;
  final allowedAptIds = apts.map((a) => a.id).toSet();
  return invoices.where((inv) => allowedAptIds.contains(inv.apartmentId)).toList();
});

final rawIssuesStreamProvider = StreamProvider<List<Map<String, dynamic>>>((ref) {
  final activeBuildingId = ref.watch(activeBuildingIdProvider);
  final controller = StreamController<List<Map<String, dynamic>>>();
  Timer? debounceTimer;
  RealtimeChannel? channel;
  var isDisposed = false;

  controller.add(const []);

  try {
    final suffix = activeBuildingId.isEmpty ? 'all' : activeBuildingId;
    final instanceSuffix = DateTime.now().microsecondsSinceEpoch;
    channel = SupabaseConfig.client
        .channel('mgmt_raw_issues_${suffix}_$instanceSuffix')
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'issue_reports',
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
});

final allIssuesProvider = FutureProvider.autoDispose<List<IssueModel>>((ref) async {
  final activeBuildingId = ref.watch(activeBuildingIdProvider);
  ref.watch(rawIssuesStreamProvider);
  final repo = ref.watch(managementRepositoryProvider);
  final apts = await ref.watch(apartmentsProvider.future);
  if (activeBuildingId.isNotEmpty && apts.isEmpty) {
    return const [];
  }
  final issues = await repo.fetchIssues();
  final hasBuildingApts = apts.any((a) => a.buildingId != null && a.buildingId!.isNotEmpty);
  if (!hasBuildingApts) return issues;
  final allowedAptIds = apts.map((a) => a.id).toSet();
  return issues.where((iss) => allowedAptIds.contains(iss.apartmentId)).toList();
});

final assignResidentProvider = FutureProvider.autoDispose.family<void, Map<String, String>>((ref, params) async {
  final repo = ref.watch(managementRepositoryProvider);
  final userId = params['user_id']!;
  final apartmentId = params['apartment_id']!;
  await repo.assignResidentToApartment(userId, apartmentId);
});

final managementApartmentVehiclesProvider = FutureProvider.autoDispose.family<List<Map<String, dynamic>>, String?>((ref, apartmentId) async {
  return ref.watch(managementRepositoryProvider).fetchResidentVehicles(apartmentId);
});

final residentInvoicesProvider = FutureProvider.autoDispose.family<List<InvoiceModel>, String?>((ref, apartmentId) async {
  return ref.watch(managementRepositoryProvider).fetchResidentInvoices(apartmentId);
});

final residentBookingsProvider = FutureProvider.autoDispose.family<List<Map<String, dynamic>>, String>((ref, userId) async {
  return ref.watch(managementRepositoryProvider).fetchResidentBookings(userId);
});

