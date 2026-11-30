import 'package:flutter_test/flutter_test.dart';
import 'package:vivona/core/sync/offline_sync_manager.dart';
import 'package:vivona/core/sync/offline_sync_queue_storage.dart';
import 'package:vivona/core/sync/sync_action_model.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('OfflineSyncManager Tests', () {
    late OfflineSyncQueueStorage storage;
    late OfflineSyncManager manager;
    late List<String> executedActionIds;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      storage = OfflineSyncQueueStorage();
      manager = OfflineSyncManager(storage: storage);
      executedActionIds = [];

      manager.registerExecutor('test_action', (action) async {
        executedActionIds.add(action.id);
      });
    });

    tearDown(() {
      manager.dispose();
    });

    test('Khi ngoại tuyến (offline), enqueueAction lưu vào storage và chưa xử lý', () async {
      manager.setOnlineStatus(false);

      final action = await manager.enqueueAction(
        actionType: 'test_action',
        endpoint: 'test_endpoint',
        payload: {'data': 'offline_payload'},
      );

      expect(manager.currentState.pendingCount, 1);
      expect(executedActionIds.isEmpty, isTrue, reason: 'Chưa được gọi khi offline');

      final pending = await storage.getPendingActions();
      expect(pending.length, 1);
      expect(pending.first.id, action.id);
    });

    test('Khi chuyển từ offline sang online, tự động kích hoạt processQueue theo thứ tự FIFO', () async {
      manager.setOnlineStatus(false);

      final a1 = await manager.enqueueAction(
        actionType: 'test_action',
        endpoint: 'e1',
        payload: {'order': 1},
        customIdempotencyKey: 'k1',
      );
      final a2 = await manager.enqueueAction(
        actionType: 'test_action',
        endpoint: 'e2',
        payload: {'order': 2},
        customIdempotencyKey: 'k2',
      );

      expect(manager.currentState.pendingCount, 2);
      expect(executedActionIds.isEmpty, isTrue);

      // Kích hoạt online
      manager.setOnlineStatus(true);

      // Chờ tiến trình bất đồng bộ hoàn thành
      await Future.delayed(const Duration(milliseconds: 100));

      expect(executedActionIds.length, 2);
      expect(executedActionIds[0], a1.id, reason: 'Tác vụ 1 phải chạy trước (FIFO)');
      expect(executedActionIds[1], a2.id, reason: 'Tác vụ 2 chạy sau');

      final pendingAfter = await storage.getPendingActions();
      expect(pendingAfter.isEmpty, isTrue, reason: 'Đã hoàn thành và dọn dẹp hàng đợi');
    });

    test('Khi executor ném lỗi mạng, retryCount tăng lên và tạm hoãn queue', () async {
      manager.setOnlineStatus(true);

      manager.registerExecutor('failing_action', (action) async {
        throw Exception('SocketException: Failed host lookup');
      });

      await manager.enqueueAction(
        actionType: 'failing_action',
        endpoint: 'fail_endpoint',
        payload: {},
      );

      await Future.delayed(const Duration(milliseconds: 100));

      final pending = await storage.getPendingActions();
      expect(pending.length, 1);
      expect(pending.first.retryCount, 1);
      expect(pending.first.lastError?.contains('SocketException'), isTrue);
      expect(manager.isOnline, isFalse, reason: 'Tự động phát hiện lỗi mạng và chuyển sang offline');
    });

    test('Không lặp lại vô hạn tác vụ failed sau 5 lần thất bại và cô lập theo userId', () async {
      var activeUid = 'user-A';
      final scopedManager = OfflineSyncManager(
        storage: storage,
        currentUserIdResolver: () => activeUid,
      );
      var runs = 0;
      scopedManager.registerExecutor('bad_rpc', (action) async {
        runs++;
        throw Exception('42501 RLS forbidden');
      });

      await storage.enqueue(
        SyncActionModel(
          id: 'poison-1',
          actionType: 'bad_rpc',
          endpoint: 'bad_rpc',
          payload: {},
          createdAt: DateTime.now(),
          retryCount: 4,
          status: SyncStatus.pending,
          idempotencyKey: 'poison-k1',
          userId: 'user-A',
        ),
      );

      final r1 = await scopedManager.processQueue();
      expect(r1.processedCount, 1);
      expect(r1.failedCount, 1);
      expect(runs, 1);

      // Lần chạy thứ 2 không được phát lại tác vụ đã chạm SyncStatus.failed
      final r2 = await scopedManager.processQueue();
      expect(r2.processedCount, 0);
      expect(runs, 1);

      // Đổi sang user-B không thấy dữ liệu hàng đợi của user-A
      activeUid = 'user-B';
      await scopedManager.enqueueAction(
        actionType: 'test_action',
        endpoint: 'e_b',
        payload: {},
        customIdempotencyKey: 'k-b',
      );
      await Future.delayed(const Duration(milliseconds: 50));
      expect(await storage.getFailedActions(userId: 'user-B'), isEmpty);
      scopedManager.dispose();
    });
  });
}
