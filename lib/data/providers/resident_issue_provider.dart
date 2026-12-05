import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/models/paginated_list.dart';
import '../../../data/models/issue_model.dart';
import '../../../data/repositories/issue_repository.dart';
import 'auth_provider.dart';
import 'resident_apartment_provider.dart';

final _issueReportsStreamProvider = StreamProvider((ref) {
  final repo = ref.watch(issueRepositoryProvider);
  final userState = ref.watch(authProvider);
  final activeAptId = ref.watch(selectedApartmentIdProvider);
  
  final userId = userState.valueOrNull?.id;
  if (userId != null || activeAptId != null) {
    return repo.streamIssues(userId: userId, apartmentId: activeAptId);
  }
  return const Stream.empty();
});

/// Notifier quản lý danh sách sự cố có phân trang (Pagination & Infinite Scroll)
class ResidentIssuePaginatedNotifier extends StateNotifier<AsyncValue<PaginatedList<IssueModel>>> {
  final IssueRepository _repo;
  final String? _apartmentId;
  static const int _pageSize = 20;
  late Future<void> initialFetchFuture;

  ResidentIssuePaginatedNotifier({
    required IssueRepository repo,
    required String? apartmentId,
  }) : this._(repo, apartmentId);

  ResidentIssuePaginatedNotifier._(this._repo, this._apartmentId)
      : super(const AsyncValue.loading()) {
    initialFetchFuture = fetchInitial();
  }

  Future<void> fetchInitial() async {
    try {
      state = const AsyncValue.loading();
      final response = await _repo.fetchIssues(
        apartmentId: _apartmentId,
        limit: _pageSize,
        offset: 0,
      );
      if (!mounted) return;
      final items = response.map((e) => IssueModel.fromJson(e)).toList();
      state = AsyncValue.data(
        PaginatedList<IssueModel>(
          items: items,
          page: 1,
          pageSize: _pageSize,
          hasMore: items.length >= _pageSize,
          isLoadingMore: false,
        ),
      );
    } catch (e, st) {
      if (!mounted) return;
      state = AsyncValue.error(e, st);
    }
  }

  Future<void> loadMore() async {
    final current = state.valueOrNull;
    if (current == null || !current.hasMore || current.isLoadingMore) return;

    state = AsyncValue.data(current.copyWith(isLoadingMore: true));
    try {
      final response = await _repo.fetchIssues(
        apartmentId: _apartmentId,
        limit: _pageSize,
        offset: current.items.length,
      );
      if (!mounted) return;
      final newItems = response.map((e) => IssueModel.fromJson(e)).toList();
      state = AsyncValue.data(
        current.copyWith(
          items: [...current.items, ...newItems],
          page: current.page + 1,
          hasMore: newItems.length >= _pageSize,
          isLoadingMore: false,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      state = AsyncValue.data(current.copyWith(isLoadingMore: false));
    }
  }

  /// Làm mới âm thầm khi có sự kiện Realtime mà không reset trạng thái loading hay mất vị trí cuộn
  Future<void> refreshSilently() async {
    final current = state.valueOrNull;
    if (current == null) {
      return fetchInitial();
    }
    final fetchCount = current.items.length > _pageSize
        ? current.items.length
        : _pageSize;
    try {
      final response = await _repo.fetchIssues(
        apartmentId: _apartmentId,
        limit: fetchCount + 1,
        offset: 0,
      );
      if (!mounted) return;
      final rawItems = response.map((e) => IssueModel.fromJson(e)).toList();
      final hasMore = rawItems.length > fetchCount;
      final items = hasMore ? rawItems.take(fetchCount).toList() : rawItems;
      final effectivePage = (items.length / _pageSize).ceil();
      state = AsyncValue.data(
        current.copyWith(
          items: items,
          page: effectivePage < 1 ? 1 : effectivePage,
          hasMore: hasMore,
          isLoadingMore: false,
        ),
      );
    } catch (_) {
      // Giữ nguyên dữ liệu đang hiển thị nếu làm mới nền gặp lỗi mạng tạm thời
    }
  }
}

final residentIssuePaginatedProvider = StateNotifierProvider.autoDispose<
    ResidentIssuePaginatedNotifier, AsyncValue<PaginatedList<IssueModel>>>((ref) {
  final repo = ref.watch(issueRepositoryProvider);
  final activeAptId = ref.watch(selectedApartmentIdProvider);
  final notifier = ResidentIssuePaginatedNotifier(
    repo: repo,
    apartmentId: activeAptId,
  );
  Timer? cooldownTimer;
  var pendingTrailingRefresh = false;
  ref.listen(_issueReportsStreamProvider, (previous, next) {
    if (!next.hasValue) return;
    if (cooldownTimer == null || !cooldownTimer!.isActive) {
      notifier.refreshSilently();
      cooldownTimer = Timer(const Duration(milliseconds: 500), () {
        if (pendingTrailingRefresh) {
          pendingTrailingRefresh = false;
          notifier.refreshSilently();
        }
      });
    } else {
      pendingTrailingRefresh = true;
    }
  });
  ref.onDispose(() => cooldownTimer?.cancel());
  return notifier;
});

/// Provider cung cấp danh sách sự cố dẫn xuất từ provider phân trang để tương thích ngược 100%
final residentIssueProvider = FutureProvider<List<IssueModel>>((ref) async {
  final notifier = ref.watch(residentIssuePaginatedProvider.notifier);
  await notifier.initialFetchFuture;
  final paginated = ref.watch(residentIssuePaginatedProvider);
  return paginated.when(
    data: (p) => p.items,
    loading: () => const [],
    error: (e, st) => throw e,
  );
});
