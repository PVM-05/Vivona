import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../core/router/app_router.dart';
import '../../core/services/push_notification_service.dart';
import '../../core/security/mfa_service.dart';
import '../../core/supabase_config.dart';
import '../../core/sync/sync_providers.dart';
import '../../core/widgets/app_storage_image.dart';
import '../models/notification_model.dart';
import '../models/user_model.dart';
import '../repositories/auth_repository.dart';
import 'notification_provider.dart';

/// Provider tự động kích hoạt đồng bộ hóa FCM Device Token và Realtime Notification Dispatcher khi người dùng đăng nhập
final fcmTokenSyncProvider = Provider<void>((ref) {
  final authState = ref.watch(authProvider);
  final user = authState.valueOrNull;
  final pushService = ref.read(pushNotificationServiceProvider);

  if (user != null) {
    pushService.safeInitialize(
      userId: user.id,
      userRole: user.role,
      onSelectNotificationRoute: navigateToRoute,
    );
    if (SupabaseConfig.isReady) {
      pushService.stopRealtimeNotificationListener();
      pushService.resetSessionStartTime();
      ref.listen<AsyncValue<List<NotificationModel>>>(
        notificationsStreamProvider,
        (_, next) {
          final notifications = next.valueOrNull;
          if (notifications != null) {
            pushService.handleRealtimeNotifications(notifications);
          }
        },
      );
    } else {
      pushService.startRealtimeNotificationListener(userId: user.id);
    }
  } else {
    pushService.setCurrentUserRole(null);
    pushService.stopRealtimeNotificationListener();
    pushService.dispose();
  }
});

/// Provider thông báo phiên làm việc hết hạn
final sessionExpiredNoticeProvider = StateProvider<bool>((ref) => false);

/// Provider thông báo tài khoản bị khóa
final accountLockedNoticeProvider = StateProvider<bool>((ref) => false);

/// Provider thông báo phiên làm việc yêu cầu hoàn tất xác thực hai yếu tố (AAL2 TOTP)
final mfaChallengeRequiredProvider = StateProvider<bool>((ref) => false);

final authProvider = StateNotifierProvider<AuthNotifier, AsyncValue<UserModel?>>((ref) {
  return AuthNotifier(ref.read(authRepositoryProvider), ref);
});

class AuthNotifier extends StateNotifier<AsyncValue<UserModel?>> {
  final AuthRepository _repository;
  final Ref? _ref;
  bool _isManualLogout = false;
  int _fetchGeneration = 0;
  StreamSubscription? _authSubscription;

  AuthNotifier(this._repository, [this._ref]) : super(const AsyncValue.loading()) {
    _checkAuthState();
  }

  Future<void> _checkAuthState() async {
    final user = _repository.currentUser;
    if (user != null) {
      await _fetchUserInfo(user.id);
    } else {
      state = const AsyncValue.data(null);
    }

    _authSubscription = _repository.authStateChanges.listen((data) {
      final AuthChangeEvent event = data.event;
      final Session? session = data.session;

      if (event == AuthChangeEvent.signedIn && session != null) {
        _ref?.read(sessionExpiredNoticeProvider.notifier).state = false;
        _ref?.read(accountLockedNoticeProvider.notifier).state = false;
        _fetchUserInfo(session.user.id);
      } else if (event == AuthChangeEvent.signedOut || (event == AuthChangeEvent.tokenRefreshed && session == null)) {
        _fetchGeneration++;
        final prevUid = state.valueOrNull?.id;
        final wasLoggedIn = prevUid != null;
        _ref?.read(mfaChallengeRequiredProvider.notifier).state = false;
        state = const AsyncValue.data(null);
        if (wasLoggedIn && !_isManualLogout) {
          _ref?.read(sessionExpiredNoticeProvider.notifier).state = true;
          unawaited(_cleanupSessionSideEffects(prevUid));
        }
        _isManualLogout = false;
      }
    });
  }

  Future<void> _fetchUserInfo(String userId) async {
    final gen = ++_fetchGeneration;
    try {
      // Chỉ đặt loading nếu đổi user ID hoặc chưa có dữ liệu để tránh chớp UI khi app resume
      if (state.valueOrNull?.id != userId) {
        state = const AsyncValue.loading();
      }
      final data = await _repository.fetchUserInfo(userId);
      if (!mounted || gen != _fetchGeneration) return;
      final userModel = UserModel.fromJson(data);

      if (userModel.isLocked) {
        _ref?.read(accountLockedNoticeProvider.notifier).state = true;
        _ref?.read(sessionExpiredNoticeProvider.notifier).state = false;
        _isManualLogout = true;
        try {
          await _cleanupSessionSideEffects(userId);
          await _repository.logout();
        } finally {
          if (mounted && gen == _fetchGeneration) {
            state = const AsyncValue.data(null);
          }
        }
        return;
      }

      // Kiểm tra xem tài khoản có bật MFA và phiên hiện tại cần nâng cấp lên AAL2 không
      // PHẢI chạy trước khi cập nhật state userModel để loại trừ hoàn toàn race condition ở GoRouter redirect gate
      if (_ref != null) {
        final mfaService = _ref.read(mfaServiceProvider);
        final needsMfa = await mfaService.needsMfaVerification();
        if (!mounted || gen != _fetchGeneration) return;
        _ref.read(mfaChallengeRequiredProvider.notifier).state = needsMfa;
      }

      if (!mounted || gen == _fetchGeneration) {
        if (mounted) state = AsyncValue.data(userModel);
      }
    } catch (e, st) {
      if (!mounted || gen != _fetchGeneration) return;
      state = AsyncValue.error(e, st);
    }
  }

  Future<void> _cleanupSessionSideEffects(String? outgoingUserId) async {
    if (_ref == null) return;
    if (outgoingUserId != null && outgoingUserId.isNotEmpty) {
      try {
        await _ref.read(pushNotificationServiceProvider).unregisterDeviceToken(outgoingUserId);
      } catch (_) {}
    }
    try {
      await _ref.read(offlineSyncQueueStorageProvider).clearAll();
    } catch (_) {}
    try {
      await _ref.read(offlineSyncManagerProvider).resetForSignOut();
    } catch (_) {}
    await AppStorageImage.clearCache();
  }

  Future<void> login(String email, String password) async {
    _ref?.read(sessionExpiredNoticeProvider.notifier).state = false;
    _ref?.read(accountLockedNoticeProvider.notifier).state = false;
    await _repository.login(email, password);
  }

  Future<void> register(String email, String password, String fullName) async {
    _ref?.read(sessionExpiredNoticeProvider.notifier).state = false;
    _ref?.read(accountLockedNoticeProvider.notifier).state = false;
    await _repository.register(email, password, fullName);
  }

  Future<void> logout() async {
    _isManualLogout = true;
    final outgoingUserId = state.valueOrNull?.id ?? _repository.currentUser?.id;
    _ref?.read(sessionExpiredNoticeProvider.notifier).state = false;
    _ref?.read(mfaChallengeRequiredProvider.notifier).state = false;
    try {
      await _cleanupSessionSideEffects(outgoingUserId);
      await _repository.logout();
    } catch (_) {
      _isManualLogout = false;
      rethrow;
    }
  }

  void clearMfaChallenge() {
    _ref?.read(mfaChallengeRequiredProvider.notifier).state = false;
  }

  void updateUser(UserModel updated) {
    state = AsyncValue.data(updated);
  }

  Future<void> refreshUser() async {
    final user = _repository.currentUser;
    if (user != null) {
      await _fetchUserInfo(user.id);
    }
  }

  @override
  void dispose() {
    _authSubscription?.cancel();
    super.dispose();
  }
}
