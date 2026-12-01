import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../repositories/handbook_repository.dart';
import '../models/emergency_contact_model.dart';
import '../models/building_rule_model.dart';
import '../models/building_amenity_model.dart';
import 'building_provider.dart';

final handbookRepositoryProvider = Provider<HandbookRepository>((ref) {
  final effectiveBuildingId = ref.watch(effectiveBuildingIdProvider);
  return HandbookRepository(effectiveBuildingId);
});

final _amenitiesStreamProvider = StreamProvider.autoDispose((ref) {
  return ref.watch(handbookRepositoryProvider).watchAmenities();
});

// Future Providers refreshed explicitly on management mutations and pull-to-refresh
final emergencyContactsProvider = FutureProvider.autoDispose<List<EmergencyContactModel>>((ref) async {
  final repo = ref.watch(handbookRepositoryProvider);
  return await repo.fetchEmergencyContacts();
});

final buildingRulesProvider = FutureProvider.autoDispose<List<BuildingRuleModel>>((ref) async {
  final repo = ref.watch(handbookRepositoryProvider);
  return await repo.fetchBuildingRules();
});

final buildingAmenitiesProvider = FutureProvider.autoDispose<List<BuildingAmenityModel>>((ref) async {
  ref.watch(_amenitiesStreamProvider);
  final repo = ref.watch(handbookRepositoryProvider);
  return await repo.fetchBuildingAmenities();
});
