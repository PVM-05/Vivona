import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/announcement_model.dart';
import '../repositories/announcement_repository.dart';
import 'building_provider.dart';
import 'resident_apartment_provider.dart';

final announcementsStreamProvider = StreamProvider<List<AnnouncementModel>>((ref) {
  final repo = ref.watch(announcementRepositoryProvider);
  final effectiveBuildingId = ref.watch(effectiveBuildingIdProvider);
  return repo.streamAnnouncements().map((list) {
    final sortedList = List<Map<String, dynamic>>.from(list);
    sortedList.sort((a, b) {
      final aPinned = a['is_pinned'] == true ? 0 : 1;
      final bPinned = b['is_pinned'] == true ? 0 : 1;
      if (aPinned != bPinned) return aPinned.compareTo(bPinned);
      return DateTime.parse(b['created_at']).compareTo(DateTime.parse(a['created_at']));
    });
    final models = sortedList.map((e) => AnnouncementModel.fromJson(e)).toList();
    if (effectiveBuildingId == null || effectiveBuildingId.isEmpty) {
      return models;
    }
    final hasAnyBuilding = models.any((a) => a.buildingId != null && a.buildingId!.isNotEmpty);
    if (!hasAnyBuilding) return models;
    return models
        .where((a) => a.buildingId == null || a.buildingId == effectiveBuildingId)
        .toList();
  });
});

/// Provider danh sách thông báo đã được lọc phù hợp với quyền hạn và căn hộ của cư dân
final residentAnnouncementsProvider = Provider<AsyncValue<List<AnnouncementModel>>>((ref) {
  final announcementsAsync = ref.watch(announcementsStreamProvider);
  final aptsAsync = ref.watch(residentApartmentsProvider);
  final selectedApt = ref.watch(currentSelectedApartmentProvider);
  final residentBldId = ref.watch(residentBuildingIdProvider);

  return announcementsAsync.whenData((allAnnouncements) {
    final residentApts = aptsAsync.valueOrNull ?? [];
    
    // Thu thập danh sách mã căn hộ, block và tầng của cư dân
    final userAptCodes = <String>{};
    final userBlocks = <String>{};
    final userBlockCodes = <String>{};
    final userFloors = <String>{};

    void collectAptTokens(Map<String, dynamic>? apt) {
      if (apt == null) return;
      final code = (apt['code'] as String?)?.trim().toUpperCase() ?? '';
      if (code.isNotEmpty) {
        userAptCodes.add(code);
        final blockPrefixMatch = RegExp(r'^([A-Z]+)').firstMatch(code);
        if (blockPrefixMatch != null) {
          final blk = blockPrefixMatch.group(1)!;
          userBlockCodes.add(blk);
          userBlocks.add('block_${blk.toLowerCase()}');
        }
        final floorMatch = RegExp(r'^[A-Z]+(\d{2})').firstMatch(code);
        if (floorMatch != null) {
          final padded = floorMatch.group(1)!;
          userFloors.add(padded);
          final parsed = int.tryParse(padded);
          if (parsed != null) userFloors.add('$parsed');
        }
      }
      final bCode = (apt['building_code'] as String?)?.trim() ?? '';
      if (bCode.isNotEmpty) {
        userBlockCodes.add(bCode.toUpperCase());
        userBlocks.add('block_${bCode.toLowerCase()}');
      }
      final floorNum = apt['floor_number'];
      if (floorNum is num) {
        final f = floorNum.toInt();
        userFloors.add('$f');
        userFloors.add(f.toString().padLeft(2, '0'));
      } else if (floorNum is String && floorNum.trim().isNotEmpty) {
        final f = int.tryParse(floorNum.trim());
        if (f != null) {
          userFloors.add('$f');
          userFloors.add(f.toString().padLeft(2, '0'));
        }
      }
    }

    for (final ra in residentApts) {
      collectAptTokens(ra['apartments'] as Map<String, dynamic>?);
    }
    if (selectedApt != null) {
      collectAptTokens(selectedApt['apartments'] as Map<String, dynamic>?);
    }

    final hasBuildingScoped = allAnnouncements.any(
      (a) => a.buildingId != null && a.buildingId!.isNotEmpty,
    );

    return allAnnouncements.where((announcement) {
      if (hasBuildingScoped &&
          residentBldId != null &&
          residentBldId.isNotEmpty &&
          announcement.buildingId != null &&
          announcement.buildingId!.isNotEmpty &&
          announcement.buildingId != residentBldId) {
        return false;
      }

      // 1. Dành cho toàn bộ cư dân
      if (announcement.targetType == 'all') return true;

      // 2. Dành cho Block cụ thể (cả format mới 'block' + targetValue và legacy 'block_a')
      if (userBlocks.contains(announcement.targetType)) return true;
      if (announcement.targetType == 'block') {
        final rawTarget =
            (announcement.targetValue ?? announcement.targetApartment ?? '')
                .trim()
                .toUpperCase()
                .replaceFirst(RegExp(r'^BLOCK[_\s]*'), '')
                .replaceFirst(RegExp(r'^T[OÒ]A\s*'), '');
        if (rawTarget.isNotEmpty && userBlockCodes.contains(rawTarget)) {
          return true;
        }
      }

      // 3. Dành cho Tầng cụ thể ('floor' + targetValue)
      if (announcement.targetType == 'floor') {
        final rawFloor =
            (announcement.targetValue ?? announcement.targetApartment ?? '')
                .trim()
                .toUpperCase()
                .replaceFirst(RegExp(r'^T[ẦA]NG\s*'), '');
        if (rawFloor.isNotEmpty) {
          if (userFloors.contains(rawFloor)) return true;
          final parsed = int.tryParse(rawFloor);
          if (parsed != null &&
              (userFloors.contains('$parsed') ||
                  userFloors.contains(parsed.toString().padLeft(2, '0')))) {
            return true;
          }
        }
      }

      // 4. Dành riêng cho căn hộ cụ thể
      if (announcement.targetType == 'apartment') {
        final target =
            (announcement.targetValue ?? announcement.targetApartment)
                ?.toUpperCase()
                .trim();
        if (target != null && userAptCodes.contains(target)) return true;
      }

      return false;
    }).toList();
  });
});

/// Provider lấy các thông báo khẩn cấp hoặc sự cố/bảo trì đang diễn ra dành cho cư dân
final activeEmergencyAnnouncementsProvider = Provider<List<AnnouncementModel>>((ref) {
  final announcementsAsync = ref.watch(residentAnnouncementsProvider);
  final announcements = announcementsAsync.valueOrNull ?? [];

  return announcements.where((a) {
    // 1. Được đánh dấu khẩn cấp
    if (a.isUrgent) return true;
    // 2. Thuộc danh mục khẩn cấp
    if (a.category == 'emergency') return true;
    // 3. Sự cố/bảo trì đang trong thời gian diễn ra
    if (a.isOngoing &&
        (a.category == 'elevator_maintenance' || a.category == 'utility_outage')) {
      return true;
    }
    return false;
  }).toList();
});


