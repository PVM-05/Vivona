import 'dart:io';
import 'dart:typed_data';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

/// Lưu vào thư mục tạm và mở ShareSheet trên thiết bị Mobile/Desktop.
Future<String?> saveAndShareBytes({
  required Uint8List bytes,
  required String fileName,
  required String mimeType,
  String? shareText,
}) async {
  final tempDir = await getTemporaryDirectory();
  final filePath = '${tempDir.path}/$fileName';
  final file = File(filePath);
  await file.writeAsBytes(bytes);

  await SharePlus.instance.share(
    ShareParams(
      files: [XFile(filePath, mimeType: mimeType, name: fileName)],
      text: shareText,
    ),
  );
  return filePath;
}
