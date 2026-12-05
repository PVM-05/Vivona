import 'dart:async';
import 'dart:isolate';

/// Thực thi tác vụ nặng trên background isolate (Mobile/Desktop).
Future<T> runInBackground<T>(FutureOr<T> Function() computation) {
  return Isolate.run(computation);
}
