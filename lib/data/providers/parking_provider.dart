import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/parking_slot_model.dart';
import '../models/parking_capacity_stats_model.dart';
import '../models/visitor_parking_ticket_model.dart';
import '../repositories/parking_repository.dart';
import 'building_provider.dart';

final parkingRepositoryProvider = Provider<ParkingRepository>((ref) {
  return ParkingRepository();
});

class ParkingFilter {
  final String? zone; // 'B1', 'B2', 'all'
  final String? type; // 'car', 'motorcycle', 'all'
  final String? status; // 'available', 'occupied', 'all'
  final String searchQuery;

  const ParkingFilter({
    this.zone,
    this.type,
    this.status,
    this.searchQuery = '',
  });

  ParkingFilter copyWith({
    String? zone,
    String? type,
    String? status,
    String? searchQuery,
    bool clearZone = false,
    bool clearType = false,
    bool clearStatus = false,
  }) {
    return ParkingFilter(
      zone: clearZone ? null : (zone ?? this.zone),
      type: clearType ? null : (type ?? this.type),
      status: clearStatus ? null : (status ?? this.status),
      searchQuery: searchQuery ?? this.searchQuery,
    );
  }
}

final parkingFilterProvider = StateProvider<ParkingFilter>((ref) {
  return const ParkingFilter();
});

final _serverParkingSlotsProvider = FutureProvider<List<ParkingSlotModel>>((ref) async {
  final repo = ref.watch(parkingRepositoryProvider);
  final serverFilter = ref.watch(
    parkingFilterProvider.select((f) => (zone: f.zone, type: f.type, status: f.status)),
  );
  final effectiveBuildingId = ref.watch(effectiveBuildingIdProvider);

  return repo.fetchSlots(
    buildingId: effectiveBuildingId,
    zone: serverFilter.zone,
    slotType: serverFilter.type,
    status: serverFilter.status,
  );
});

/// Provider danh sách ô đỗ tầng hầm theo bộ lọc (tách tìm kiếm client khỏi query server)
final parkingSlotsProvider = FutureProvider<List<ParkingSlotModel>>((ref) async {
  final slots = await ref.watch(_serverParkingSlotsProvider.future);
  final searchQuery = ref.watch(
    parkingFilterProvider.select((f) => f.searchQuery),
  );

  if (searchQuery.trim().isEmpty) {
    return slots;
  }

  final query = searchQuery.trim().toLowerCase();
  return slots.where((s) {
    final slotMatch = s.slotNumber.toLowerCase().contains(query);
    final plateMatch = (s.licensePlate ?? '').toLowerCase().contains(query);
    final aptMatch = (s.apartmentCode ?? '').toLowerCase().contains(query);
    return slotMatch || plateMatch || aptMatch;
  }).toList();
});

/// Provider thống kê sức chứa bãi xe
final parkingCapacityStatsProvider = FutureProvider<ParkingCapacityStatsModel>((ref) async {
  final repo = ref.watch(parkingRepositoryProvider);
  final effectiveBuildingId = ref.watch(effectiveBuildingIdProvider);
  return repo.fetchCapacityStats(buildingId: effectiveBuildingId);
});

/// Provider danh sách vé xe vãng lai đang đỗ
final activeVisitorTicketsProvider = FutureProvider<List<VisitorParkingTicketModel>>((ref) async {
  final repo = ref.watch(parkingRepositoryProvider);
  final effectiveBuildingId = ref.watch(effectiveBuildingIdProvider);
  return repo.fetchActiveVisitorTickets(buildingId: effectiveBuildingId);
});

