import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/supabase_config.dart';
import '../models/vehicle_model.dart';
import '../repositories/vehicle_repository.dart';
import 'auth_provider.dart';
import 'building_provider.dart';
import 'dashboard_providers.dart';
import 'resident_apartment_provider.dart';

final vehicleRepositoryProvider = Provider<VehicleRepository>((ref) {
  final effectiveBuildingId = ref.watch(effectiveBuildingIdProvider);
  return VehicleRepository(null, effectiveBuildingId);
});

/// Lấy ID căn hộ của cư dân đang đăng nhập
final residentApartmentIdProvider = FutureProvider<String?>((ref) async {
  final selectedId = ref.watch(selectedApartmentIdProvider);
  if (selectedId != null && selectedId.isNotEmpty) {
    return selectedId;
  }

  final user = ref.watch(authProvider).valueOrNull;
  if (user == null) return null;

  final res = await SupabaseConfig.client
      .from('residents_apartments')
      .select('apartment_id')
      .eq('user_id', user.id)
      .limit(1)
      .maybeSingle();

  if (res != null && res['apartment_id'] != null) {
    return res['apartment_id'] as String;
  }
  return null;
});

/// Stream danh sách phương tiện theo từng căn hộ cụ thể
final apartmentVehiclesProvider = StreamProvider.family<List<VehicleModel>, String>((ref, apartmentId) {
  final repo = ref.watch(vehicleRepositoryProvider);
  return repo.streamVehiclesByApartment(apartmentId);
});

/// Lắng nghe danh sách phương tiện của chính căn hộ cư dân hiện tại
final residentVehiclesProvider = StreamProvider<List<VehicleModel>>((ref) {
  final aptIdAsync = ref.watch(residentApartmentIdProvider);
  return aptIdAsync.when(
    data: (aptId) {
      if (aptId == null) return const Stream.empty();
      final repo = ref.watch(vehicleRepositoryProvider);
      return repo.streamVehiclesByApartment(aptId);
    },
    loading: () => const Stream.empty(),
    error: (e, st) => const Stream.empty(),
  );
});

/// Lấy số lượng xe máy và ô tô theo apartmentId phục vụ tự động điền hóa đơn
final apartmentVehicleCountsProvider = FutureProvider.family<Map<String, int>, String>((ref, apartmentId) async {
  final repo = ref.watch(vehicleRepositoryProvider);
  return await repo.getVehicleCounts(apartmentId);
});

/// Danh sách toàn bộ xe dành cho Ban Quản Lý (lọc theo status & tòa nhà)
final allVehiclesProvider = FutureProvider.family<List<VehicleModel>, String?>((ref, status) async {
  ref.watch(effectiveBuildingIdProvider);
  final repo = ref.watch(vehicleRepositoryProvider);
  return await repo.getAllVehicles(status: status);
});

/// Số lượng xe đang chờ BQL phê duyệt (tổng hợp qua KPI RPC)
final pendingVehiclesCountProvider = FutureProvider<int>((ref) async {
  try {
    final kpis = await ref.watch(buildingDashboardKpisProvider.future);
    return kpis.pendingVehiclesCount;
  } catch (_) {
    return 0;
  }
});

/// Số lượng xe máy đang hoạt động (pending hoặc approved) của căn hộ để kiểm tra hạn mức 2 xe máy
final apartmentActiveMotorbikeCountProvider = FutureProvider.family<int, String>((ref, apartmentId) async {
  final repo = ref.watch(vehicleRepositoryProvider);
  return await repo.getActiveMotorbikeCount(apartmentId);
});

