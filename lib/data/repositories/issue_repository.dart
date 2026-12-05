import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../core/supabase_config.dart';
import '../../core/utils/app_logger.dart';
import '../models/issue_rating_model.dart';

final issueRepositoryProvider = Provider<IssueRepository>((ref) {
  return IssueRepository();
});

class CreateIssueResult {
  final String issueId;
  final bool imageUploadFailed;

  const CreateIssueResult({
    required this.issueId,
    this.imageUploadFailed = false,
  });
}

class IssueRepository {
  final SupabaseClient _client;

  IssueRepository([SupabaseClient? client]) : _client = client ?? SupabaseConfig.client;

  Future<CreateIssueResult> createIssue({
    required String reporterId,
    String? apartmentId,
    required String description,
    String priority = 'low',
    String category = 'other',
    File? imageFile,
    List<File>? imageFiles,
    List<({Uint8List bytes, String extension})>? imageBytesList,
    double? aiCategoryConfidence,
    String? aiSuggestedCategory,
    String? aiSuggestedPriority,
    String? aiTriageReason,
    bool isHazardous = false,
    bool autoAssign = false,
  }) async {
    // 1. Get apartment_id
    String targetApartmentId = apartmentId ?? '';
    if (targetApartmentId.isEmpty) {
      final linkData = await _client
          .from('residents_apartments')
          .select('apartment_id')
          .eq('user_id', reporterId)
          .limit(1)
          .maybeSingle();
      if (linkData == null || linkData['apartment_id'] == null) {
        throw Exception('Không tìm thấy thông tin căn hộ liên kết của cư dân.');
      }
      targetApartmentId = linkData['apartment_id'] as String;
    }

    // 2. Insert issue_reports
    final issueData = await _client.from('issue_reports').insert({
      'apartment_id': targetApartmentId,
      'reporter_id': reporterId,
      'description': description,
      'priority': priority,
      'category': category,
      'ai_category_confidence': ?aiCategoryConfidence,
      'ai_suggested_category': ?aiSuggestedCategory,
      'ai_suggested_priority': ?aiSuggestedPriority,
      'ai_triage_reason': ?aiTriageReason,
      'is_hazardous': isHazardous,
    }).select().single();
    
    final issueId = issueData['id'] as String;

    // 3. Upload images if provided (bọc try-catch để cách ly lỗi upload ảnh)
    final uploadEntries = <({Future<Uint8List> Function() readBytes, String ext})>[
      if (imageBytesList != null && imageBytesList.isNotEmpty)
        ...imageBytesList.map((b) => (readBytes: () async => b.bytes, ext: b.extension))
      else if (imageFiles != null && imageFiles.isNotEmpty)
        ...imageFiles.map((f) => (
              readBytes: () => f.readAsBytes(),
              ext: f.path.contains('.') ? f.path.split('.').last : 'jpg',
            ))
      else if (imageFile != null)
        (
          readBytes: () => imageFile.readAsBytes(),
          ext: imageFile.path.contains('.') ? imageFile.path.split('.').last : 'jpg',
        ),
    ];

    bool imageUploadFailed = false;
    if (uploadEntries.isNotEmpty) {
      final uploadResults = await Future.wait(
        List.generate(uploadEntries.length, (i) async {
          try {
            final entry = uploadEntries[i];
            final fileExt = entry.ext.isEmpty ? 'jpg' : entry.ext;
            final fileName =
                '$reporterId/$issueId/${DateTime.now().millisecondsSinceEpoch}_$i.$fileExt';
            final bytes = await entry.readBytes();

            await _client.storage.from('issue-images').uploadBinary(fileName, bytes);

            // Lưu trực tiếp object path (fileName) vào cơ sở dữ liệu để bảo mật cho bucket private
            await _client.from('issue_images').insert({
              'issue_report_id': issueId,
              'image_url': fileName,
              'image_role': 'report',
            });
            return true;
          } catch (e, stack) {
            AppLogger.e('Lỗi tải ảnh sự cố lên Storage: $e', e, stack);
            return false;
          }
        }),
      );
      imageUploadFailed = uploadResults.any((ok) => !ok);
    }

    if (autoAssign) {
      try {
        await autoAssignIssue(issueId, autoAssign: true);
      } catch (e, stack) {
        AppLogger.w('Không thể tự động gán kỹ thuật viên cho sự cố $issueId: $e', e, stack);
      }
    }

    return CreateIssueResult(
      issueId: issueId,
      imageUploadFailed: imageUploadFailed,
    );
  }

  /// Gọi RPC phân loại và tự động gán KTV theo chuyên môn và cân bằng tải
  Future<Map<String, dynamic>> autoAssignIssue(String issueId, {bool autoAssign = true}) async {
    final response = await _client.rpc('triage_and_auto_assign_issue', params: {
      'p_issue_id': issueId,
      'p_auto_assign': autoAssign,
    });
    return Map<String, dynamic>.from(response as Map);
  }

  Stream<List<Map<String, dynamic>>> streamIssues({String? userId, String? apartmentId}) async* {
    if (userId == null && apartmentId == null) yield* const Stream<List<Map<String, dynamic>>>.empty();
    try {
      String targetAptId = apartmentId ?? '';
      if (targetAptId.isEmpty && userId != null) {
        final linkData = await _client
            .from('residents_apartments')
            .select('apartment_id')
            .eq('user_id', userId)
            .limit(1)
            .maybeSingle();
        targetAptId = linkData?['apartment_id'] as String? ?? '';
      }
      if (targetAptId.isNotEmpty) {
        yield* _client.from('issue_reports').stream(primaryKey: ['id']).eq('apartment_id', targetAptId).map((list) => list);
      } else {
        yield* const Stream<List<Map<String, dynamic>>>.empty();
      }
    } catch (_) {
      yield* const Stream<List<Map<String, dynamic>>>.empty();
    }
  }

  Future<List<Map<String, dynamic>>> fetchIssues({
    String? apartmentId,
    int? limit,
    int? offset,
  }) async {
    var query = _client
        .from('issue_reports')
        .select('*, apartments(*), users:reporter_id(*), issue_images(image_url, image_role)');
    if (apartmentId != null && apartmentId.isNotEmpty) {
      query = query.eq('apartment_id', apartmentId);
    }
    final orderedQuery = query.order('created_at', ascending: false);
    if (limit != null && offset != null) {
      final response = await orderedQuery.range(offset, offset + limit - 1);
      return List<Map<String, dynamic>>.from(response);
    } else if (limit != null) {
      final response = await orderedQuery.limit(limit);
      return List<Map<String, dynamic>>.from(response);
    }
    final response = await orderedQuery;
    return List<Map<String, dynamic>>.from(response);
  }

  Future<void> deleteIssue({
    required String issueId,
    List<String>? imageUrls,
  }) async {
    // 1. Xóa bản ghi trong bảng issue_reports (issue_images tự động xóa qua ON DELETE CASCADE)
    await _client.from('issue_reports').delete().eq('id', issueId);

    // 2. Dọn dẹp ảnh trên Supabase Storage nếu có
    if (imageUrls != null && imageUrls.isNotEmpty) {
      try {
        final filePaths = imageUrls
            .map(extractStoragePath)
            .where((p) => p.isNotEmpty)
            .toList();
        if (filePaths.isNotEmpty) {
          await _client.storage.from('issue-images').remove(filePaths);
        }
      } catch (e) {
        AppLogger.w('Không thể dọn dẹp ảnh trên storage khi xóa phản ánh: $e');
      }
    }
  }

  Future<void> updateIssue({
    required String issueId,
    required String reporterId,
    required String description,
    List<String>? removedImageUrls,
    List<File>? newImageFiles,
    List<({Uint8List bytes, String extension})>? newImageBytesList,
  }) async {
    // 1. Cập nhật mô tả (DB Trigger tự động phân loại lại priority)
    await _client.from('issue_reports').update({
      'description': description,
    }).eq('id', issueId);

    // 2. Xóa các ảnh được đánh dấu gỡ bỏ
    if (removedImageUrls != null && removedImageUrls.isNotEmpty) {
      await _client
          .from('issue_images')
          .delete()
          .eq('issue_report_id', issueId)
          .inFilter('image_url', removedImageUrls);

      try {
        final filePaths = removedImageUrls
            .map(extractStoragePath)
            .where((p) => p.isNotEmpty)
            .toList();
        if (filePaths.isNotEmpty) {
          await _client.storage.from('issue-images').remove(filePaths);
        }
      } catch (e) {
        AppLogger.w('Không thể xóa file ảnh cũ khỏi storage: $e');
      }
    }

    // 3. Tải lên các ảnh mới nếu có (song song kèm rollback Storage nếu lỗi DB)
    final newEntries = <({Future<Uint8List> Function() readBytes, String ext})>[
      if (newImageBytesList != null && newImageBytesList.isNotEmpty)
        ...newImageBytesList.map((b) => (readBytes: () async => b.bytes, ext: b.extension))
      else if (newImageFiles != null && newImageFiles.isNotEmpty)
        ...newImageFiles.map((f) => (
              readBytes: () => f.readAsBytes(),
              ext: f.path.contains('.') ? f.path.split('.').last : 'jpg',
            )),
    ];

    if (newEntries.isNotEmpty) {
      final uploadedPaths = <String>[];
      try {
        final paths = await Future.wait(
          List.generate(newEntries.length, (i) async {
            final entry = newEntries[i];
            final fileExt = entry.ext.isEmpty ? 'jpg' : entry.ext;
            final fileName =
                '$reporterId/$issueId/${DateTime.now().millisecondsSinceEpoch}_new_$i.$fileExt';
            final bytes = await entry.readBytes();
            await _client.storage.from('issue-images').uploadBinary(fileName, bytes);
            uploadedPaths.add(fileName);
            return fileName;
          }),
        );
        await _client.from('issue_images').insert(
              paths
                  .map(
                    (path) => {
                      'issue_report_id': issueId,
                      'image_url': path,
                    },
                  )
                  .toList(),
            );
      } catch (e, stack) {
        if (uploadedPaths.isNotEmpty) {
          try {
            await _client.storage.from('issue-images').remove(uploadedPaths);
          } catch (_) {}
        }
        AppLogger.e('Lỗi tải ảnh mới khi chỉnh sửa sự cố: $e', e, stack);
        rethrow;
      }
    }
  }

  /// Lấy danh sách comment của một sự cố, kèm thông tin người gửi.
  Future<List<Map<String, dynamic>>> fetchComments(String issueReportId) async {
    final response = await _client
        .from('issue_comments')
        .select('*, users:user_id(full_name, role)')
        .eq('issue_report_id', issueReportId)
        .order('created_at', ascending: true);
    return List<Map<String, dynamic>>.from(response);
  }

  /// Stream realtime danh sách comment (không join — dùng kết hợp với fetchComments).
  Stream<List<Map<String, dynamic>>> streamComments(String issueReportId) {
    return _client
        .from('issue_comments')
        .stream(primaryKey: ['id'])
        .eq('issue_report_id', issueReportId)
        .order('created_at', ascending: true);
  }

  /// Gửi comment mới.
  Future<void> addComment({
    required String issueReportId,
    required String userId,
    required String content,
  }) async {
    await _client.from('issue_comments').insert({
      'issue_report_id': issueReportId,
      'user_id': userId,
      'content': content,
    });
  }

  /// Lấy đánh giá dịch vụ của một sự cố
  Future<IssueRatingModel?> fetchRatingForIssue(String issueId) async {
    try {
      final response = await _client
          .from('issue_ratings')
          .select('*, users:reporter_id(full_name)')
          .eq('issue_report_id', issueId)
          .maybeSingle();

      if (response == null) return null;
      return IssueRatingModel.fromJson(response);
    } catch (_) {
      // Trả về null an toàn nếu bảng chưa được tạo hoặc chưa có đánh giá
      return null;
    }
  }

  /// Gửi đánh giá dịch vụ mới cho sự cố đã hoàn thành
  Future<IssueRatingModel> submitRating({
    required String issueReportId,
    required String reporterId,
    required int speedRating,
    required int attitudeRating,
    required int qualityRating,
    String? comment,
  }) async {
    final overall =
        ((speedRating + attitudeRating + qualityRating) / 3.0).round().clamp(1, 5);
    final response = await _client.from('issue_ratings').insert({
      'issue_report_id': issueReportId,
      'reporter_id': reporterId,
      'user_id': reporterId,
      'rating': overall,
      'speed_rating': speedRating,
      'attitude_rating': attitudeRating,
      'quality_rating': qualityRating,
      if (comment != null && comment.trim().isNotEmpty) 'comment': comment.trim(),
    }).select('*, users:reporter_id(full_name)').single();

    return IssueRatingModel.fromJson(response);
  }

  /// Chỉnh sửa đánh giá dịch vụ
  Future<IssueRatingModel> updateRating({
    required String ratingId,
    required int speedRating,
    required int attitudeRating,
    required int qualityRating,
    String? comment,
  }) async {
    final overall =
        ((speedRating + attitudeRating + qualityRating) / 3.0).round().clamp(1, 5);
    final response = await _client.from('issue_ratings').update({
      'rating': overall,
      'speed_rating': speedRating,
      'attitude_rating': attitudeRating,
      'quality_rating': qualityRating,
      'comment': comment?.trim().isNotEmpty == true ? comment!.trim() : null,
      'updated_at': DateTime.now().toIso8601String(),
    }).eq('id', ratingId).select('*, users:reporter_id(full_name)').single();

    return IssueRatingModel.fromJson(response);
  }

  /// Lắng nghe thay đổi bảng issue_ratings qua Realtime
  Stream<List<Map<String, dynamic>>> streamRatings() {
    return _client.from('issue_ratings').stream(primaryKey: ['id']);
  }

  /// Trích xuất object path thuần túy từ URL hoặc path hiện có
  static String extractStoragePath(String urlOrPath) {
    if (urlOrPath.isEmpty) return '';
    if (urlOrPath.startsWith('http://') || urlOrPath.startsWith('https://')) {
      final uri = Uri.tryParse(urlOrPath);
      if (uri != null) {
        final segments = uri.pathSegments;
        final bucketIndex = segments.indexOf('issue-images');
        if (bucketIndex != -1 && bucketIndex + 1 < segments.length) {
          return segments.sublist(bucketIndex + 1).join('/');
        }
      }
    }
    return urlOrPath;
  }

  /// Trích xuất object path và sinh Signed URL mới cho ảnh sự cố
  Future<String> getSignedImageUrl(String urlOrPath, {int expiresIn = 60 * 60 * 24 * 30}) async {
    try {
      if (urlOrPath.isEmpty) return '';
      final objectPath = extractStoragePath(urlOrPath);
      return await _client.storage.from('issue-images').createSignedUrl(objectPath, expiresIn);
    } catch (_) {
      return urlOrPath;
    }
  }
}
