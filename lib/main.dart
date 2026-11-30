import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:timeago/timeago.dart' as timeago;
import 'core/env_loader_stub.dart'
    if (dart.library.io) 'core/env_loader_io.dart';
import 'core/services/push_notification_service.dart';
import 'core/supabase_config.dart';
import 'core/theme/app_theme.dart';
import 'core/theme/accessibility_provider.dart';
import 'core/theme/theme_mode_provider.dart';
import 'core/router/app_router.dart';
import 'core/utils/provider_logger.dart';
import 'data/providers/auth_provider.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (kReleaseMode) {
    // Tắt debugPrint ở bản phát hành nhằm ngăn rò rỉ FCM token và nội dung thông báo qua logcat/console
    debugPrint = (String? message, {int? wrapWidth}) {};
  }

  // Ở môi trường dev non-release, hỗ trợ nạp file .env cục bộ (nếu có); bản release bắt buộc dùng --dart-define
  if (!kReleaseMode && !kIsWeb) {
    await loadLocalDevEnvIfPresent();
  }
  await SupabaseConfig.initialize();

  if (!SupabaseConfig.isReady) {
    runApp(const ConfigurationMissingApp());
    return;
  }

  // Khởi tạo Firebase (FCM) an toàn (tương thích Web lẫn Mobile)
  try {
    final isMobileOrMac =
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.macOS;
    if (kIsWeb || isMobileOrMac) {
      await Firebase.initializeApp();
      FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);
    }
  } catch (e) {
    debugPrint("Firebase chưa thể khởi tạo: $e");
  }

  await initializeDateFormatting('vi', null);
  timeago.setLocaleMessages('vi', timeago.ViMessages());
  runApp(
    ProviderScope(
      observers: [if (kDebugMode) ProviderLogger()],
      child: const MyApp(),
    ),
  );
}

class ConfigurationMissingApp extends StatelessWidget {
  const ConfigurationMissingApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(24.0),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.settings_suggest_outlined, size: 72, color: Colors.amber),
                  const SizedBox(height: 24),
                  const Text(
                    'Chưa Cấu Hình Supabase',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Ứng dụng cần thông tin kết nối Supabase hợp lệ để hoạt động.\n'
                    'Vui lòng truyền cấu hình dự án (SUPABASE_URL, SUPABASE_ANON_KEY) qua cờ --dart-define-from-file=.env hoặc --dart-define.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.grey, fontSize: 14, height: 1.5),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class MyApp extends ConsumerWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Tự động đồng bộ FCM token khi người dùng đăng nhập
    ref.watch(fcmTokenSyncProvider);

    final fontScale = ref.watch(fontSizeScaleProvider);
    final router = ref.watch(appRouterProvider);

    return MaterialApp.router(
      title: 'Vivona — Quản lý Chung cư',
      theme: AppTheme.lightTheme,
      darkTheme: AppTheme.darkTheme,
      themeMode: ref.watch(themeModeProvider),
      routerConfig: router,
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [
        Locale('vi', 'VN'),
        Locale('en', 'US'),
      ],
      locale: const Locale('vi', 'VN'),
      builder: (context, child) {
        final systemScale = MediaQuery.of(context).textScaler.scale(1.0);
        return MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(systemScale * fontScale),
          ),
          child: child ?? const SizedBox.shrink(),
        );
      },
    );
  }
}
