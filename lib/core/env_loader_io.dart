import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';

/// Nạp tệp `.env` từ đĩa cục bộ khi chạy debug/profile trên mobile/desktop (không đóng gói `.env` vào assets).
Future<void> loadLocalDevEnvIfPresent() async {
  try {
    final envFile = File('.env');
    if (envFile.existsSync()) {
      dotenv.loadFromString(envString: envFile.readAsStringSync());
    }
  } catch (e) {
    debugPrint('Không thể nạp .env cục bộ: $e');
  }
}
