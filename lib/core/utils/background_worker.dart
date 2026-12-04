import 'dart:async';
import 'dart:isolate';
import 'package:flutter/foundation.dart';

/// Thực thi các tác vụ tính toán nặng (đọc/xuất Excel, kết xuất PDF, băm SHA-256 JSON)
/// trên background Isolate ở Mobile/Desktop để giữ khung hình 60/120 FPS,
/// đồng thời fallback an toàn sang luồng bất đồng bộ trên nền tảng Web.
Future<T> runInBackground<T>(FutureOr<T> Function() computation) async {
  if (kIsWeb) {
    return await Future<T>(computation);
  }
  return await Isolate.run(computation);
}
