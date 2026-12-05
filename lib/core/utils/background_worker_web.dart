import 'dart:async';

/// Thực thi tác vụ bất đồng bộ trên Web (không dùng dart:isolate).
Future<T> runInBackground<T>(FutureOr<T> Function() computation) {
  return Future<T>(computation);
}
