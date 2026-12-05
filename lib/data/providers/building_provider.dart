import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/supabase_config.dart';
import '../models/building_model.dart';
import '../repositories/building_repository.dart';
import 'auth_provider.dart';
import 'resident_apartment_provider.dart';

final buildingRepositoryProvider = Provider<BuildingRepository>((ref) {
  return BuildingRepository();
});

/// Danh sách toàn bộ các tòa nhà đang hoạt động
final allBuildingsProvider = FutureProvider<List<BuildingModel>>((ref) async {
  final repo = ref.watch(buildingRepositoryProvider);
  return repo.getAllActiveBuildings();
});

/// Danh sách các tòa nhà mà user hiện tại được phân quyền quản lý
final userBuildingsProvider = FutureProvider<List<BuildingModel>>((ref) async {
  final repo = ref.watch(buildingRepositoryProvider);
  final authUser = ref.watch(authProvider).valueOrNull;
  String? userId = authUser?.id;
  if (userId == null) {
    try {
      userId = SupabaseConfig.client.auth.currentUser?.id;
    } catch (_) {}
  }

  if (userId == null) {
    return const <BuildingModel>[];
  }

  final assigned = await repo.getUserAssignedBuildings(userId);
  if (assigned.isNotEmpty) return assigned;

  if (authUser?.isAdmin == true) {
    return repo.getAllActiveBuildings();
  }
  return const <BuildingModel>[];
});

/// Quản lý ID tòa nhà đang được chọn làm ngữ cảnh làm việc của Ban Quản Lý
class ActiveBuildingIdNotifier extends StateNotifier<String> {
  ActiveBuildingIdNotifier() : super(BuildingRepository.kDefaultCanonicalBuildingId);

  String get currentBuildingId => state;

  void setBuildingId(String buildingId) {
    state = buildingId;
  }

  void reset() {
    state = BuildingRepository.kDefaultCanonicalBuildingId;
  }
}

final activeBuildingIdProvider =
    StateNotifierProvider<ActiveBuildingIdNotifier, String>((ref) {
  final notifier = ActiveBuildingIdNotifier();

  // Tự động đặt lại ngữ cảnh tòa nhà mặc định khi đăng xuất hoặc đổi tài khoản
  ref.listen(authProvider, (previous, next) {
    final prevId = previous?.valueOrNull?.id;
    final nextId = next.valueOrNull?.id;
    if (nextId == null || (prevId != null && prevId != nextId)) {
      notifier.reset();
    }
  });

  // Đồng bộ tự động sang tòa nhà thật đầu tiên được phân quyền nếu ID hiện tại không thuộc danh sách
  ref.listen<AsyncValue<List<BuildingModel>>>(userBuildingsProvider, (_, next) {
    final list = next.valueOrNull;
    if (list != null && list.isNotEmpty) {
      final hasCurrent = list.any((b) => b.id == notifier.currentBuildingId);
      if (!hasCurrent) {
        notifier.setBuildingId(list.first.id);
      }
    }
  });

  return notifier;
});

/// Thông tin chi tiết tòa nhà đang được chọn
final activeBuildingProvider = FutureProvider<BuildingModel?>((ref) async {
  final activeId = ref.watch(activeBuildingIdProvider);
  final repo = ref.watch(buildingRepositoryProvider);
  return repo.getBuildingById(activeId);
});

/// Thông tin chi tiết tòa nhà của căn hộ cư dân đang chọn
final residentBuildingProvider = FutureProvider<BuildingModel?>((ref) async {
  final buildingId = ref.watch(residentBuildingIdProvider);
  if (buildingId == null || buildingId.isEmpty) return null;
  final repo = ref.watch(buildingRepositoryProvider);
  return repo.getBuildingById(buildingId);
});

/// Provider tìm kiếm thông tin tòa nhà theo ID
final buildingByIdProvider = FutureProvider.family<BuildingModel?, String>((ref, buildingId) async {
  if (buildingId.isEmpty) return null;
  final repo = ref.watch(buildingRepositoryProvider);
  return repo.getBuildingById(buildingId);
});

/// Ngữ cảnh building_id hiệu lực theo vai trò hiện tại (trả về null khi chưa đăng nhập / unit test)
final effectiveBuildingIdProvider = Provider<String?>((ref) {
  final user = ref.watch(authProvider).valueOrNull;
  if (user == null) return null;
  if (user.isManagement) {
    final id = ref.watch(activeBuildingIdProvider);
    return id.isNotEmpty ? id : null;
  }
  final resBldId = ref.watch(residentBuildingIdProvider);
  return (resBldId != null && resBldId.isNotEmpty) ? resBldId : null;
});
