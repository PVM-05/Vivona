import 'dart:typed_data';
import 'package:share_plus/share_plus.dart';

/// Lưu và tải/chia sẻ file an toàn trên trình duyệt Web (không dùng dart:io / path_provider).
Future<String?> saveAndShareBytes({
  required Uint8List bytes,
  required String fileName,
  required String mimeType,
  String? shareText,
}) async {
  await SharePlus.instance.share(
    ShareParams(
      files: [XFile.fromData(bytes, mimeType: mimeType, name: fileName)],
      text: shareText,
    ),
  );
  return fileName;
}
