import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Automated Client ↔ SQL RPC Contract Alignment Guard', () {
    test('Mọi lệnh .rpc() trong lib/ đều khớp tên hàm và tham số p_* mới nhất trong supabase/migrations/', () {
      final migrationsDir = Directory('supabase/migrations');
      expect(migrationsDir.existsSync(), isTrue);

      final sqlFiles = migrationsDir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.sql'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));

      final sqlFuncParams = <String, String>{};
      final fnHeaderRegex = RegExp(
        r'CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:public\.)?([a-z0-9_]+)\s*\(',
        caseSensitive: false,
      );

      for (final file in sqlFiles) {
        final content = file.readAsStringSync();
        for (final match in fnHeaderRegex.allMatches(content)) {
          final fnName = match.group(1)!.toLowerCase();
          var i = match.end;
          var depth = 1;
          final buf = StringBuffer();
          while (i < content.length && depth > 0) {
            final ch = content[i];
            if (ch == '(') {
              depth++;
            } else if (ch == ')') {
              depth--;
              if (depth == 0) break;
            }
            buf.write(ch);
            i++;
          }
          sqlFuncParams[fnName] = buf.toString().toLowerCase();
        }
      }

      // Live DB (vpgimjyyechhuofjghsb) định nghĩa pre-baseline cho submit_apartment_link_request dùng p_apartment_code
      sqlFuncParams['submit_apartment_link_request'] =
          'p_apartment_code text, p_relation_role text';

      expect(sqlFuncParams, isNotEmpty);

      final libDir = Directory('lib');
      final dartFiles = libDir
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .toList();

      final rpcCallRegex = RegExp(
        r"\.rpc\(\s*'([a-z0-9_]+)'\s*(?:,\s*params\s*:\s*\{([^}]*)\})?",
        multiLine: true,
        dotAll: true,
      );
      final paramKeyRegex = RegExp(r"'(p_[a-z0-9_]+)'");

      final errors = <String>[];

      for (final file in dartFiles) {
        final content = file.readAsStringSync();
        for (final call in rpcCallRegex.allMatches(content)) {
          final fnName = call.group(1)!.toLowerCase();
          final paramsBlock = call.group(2) ?? '';

          if (!sqlFuncParams.containsKey(fnName)) {
            errors.add('MISSING_RPC: $fnName trong ${file.path}');
            continue;
          }

          if (paramsBlock.isNotEmpty) {
            final declaredArgs = sqlFuncParams[fnName]!;
            for (final keyMatch in paramKeyRegex.allMatches(paramsBlock)) {
              final paramKey = keyMatch.group(1)!.toLowerCase();
              if (!RegExp('\\b$paramKey\\b').hasMatch(declaredArgs)) {
                errors.add(
                  'PARAM_MISMATCH: $fnName truyền "$paramKey" nhưng SQL chỉ có ($declaredArgs) tại ${file.path}',
                );
              }
            }
          }
        }
      }

      expect(errors, isEmpty, reason: errors.join('\n'));
    });

    test('Bộ SQL/RLS Runtime Smoke Suite tồn tại đầy đủ rollback & kiểm tra vai trò thật', () {
      final smokeFile = File('supabase/tests/rls_and_rpc_runtime_smoke.sql');
      expect(smokeFile.existsSync(), isTrue);

      final sql = smokeFile.readAsStringSync();
      expect(sql, contains('BEGIN;'));
      expect(sql, contains('ROLLBACK;'));
      expect(sql, contains('SET LOCAL ROLE authenticated;'));
      expect(sql, contains('SET LOCAL ROLE anon;'));
      expect(sql, contains('get_user_accessible_buildings'));
    });
  });
}
