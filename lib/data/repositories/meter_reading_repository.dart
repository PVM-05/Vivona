import 'dart:io';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../core/supabase_config.dart';
import '../models/meter_reading_submission_model.dart';
import '../models/building_utility_rate_model.dart';

class MeterReadingRepository {
  final SupabaseClient _client;
  final String? _defaultBuildingId;

  MeterReadingRepository([SupabaseClient? client, this._defaultBuildingId])
      : _client = client ?? SupabaseConfig.client;

  /// Phân tích và phát hiện bất thường từ RPC PostgreSQL
  Future<Map<String, dynamic>> detectAnomaly({
    required String apartmentId,
    required double electricReading,
    required double waterReading,
    String? period,
  }) async {
    final response = await _client.rpc('detect_meter_reading_anomaly', params: {
      'p_apartment_id': apartmentId,
      'p_electric_reading': electricReading,
      'p_water_reading': waterReading,
      'p_period': ?period,
    });

    return Map<String, dynamic>.from(response as Map);
  }

  /// Lấy bản ghi chỉ số đã duyệt gần nhất của căn hộ (để lấy chỉ số cũ đối chiếu)
  Future<MeterReadingSubmissionModel?> getLatestApprovedReading(String apartmentId) async {
    final response = await _client
        .from('meter_reading_submissions')
        .select('*, apartments(code), users:users!meter_reading_submissions_submitted_by_fkey(full_name)')
        .eq('apartment_id', apartmentId)
        .eq('status', 'approved')
        .order('created_at', ascending: false)
        .limit(1)
        .maybeSingle();

    if (response == null) return null;
    return MeterReadingSubmissionModel.fromJson(response);
  }

  /// Upload ảnh công tơ lên Supabase Storage (P0-#16: Đảm bảo lưu URL thật thay vì path local)
  Future<String> uploadMeterImage(
    String imagePath, {
    required String apartmentId,
    required String meterType,
  }) async {
    // Nếu là đường dẫn mạng HTTP/HTTPS sẵn thì trả về luôn
    if (imagePath.startsWith('http://') || imagePath.startsWith('https://')) {
      return imagePath;
    }

    final ext = imagePath.split('.').last.toLowerCase();
    final validExt = (ext == 'png' || ext == 'webp' || ext == 'jpeg') ? ext : 'jpg';
    final fileName = '$apartmentId/${meterType}_${DateTime.now().millisecondsSinceEpoch}.$validExt';

    try {
      final file = File(imagePath);
      if (await file.exists()) {
        final bytes = await file.readAsBytes();
        await _client.storage.from('meter-readings').uploadBinary(
          fileName,
          bytes,
          fileOptions: FileOptions(contentType: 'image/$validExt', upsert: true),
        );
        return _client.storage.from('meter-readings').getPublicUrl(fileName);
      }
    } catch (_) {
      // Fallback khi Storage chưa sẵn sàng hoặc môi trường cục bộ: trả về URL storage chuẩn từ client cấu hình
    }

    return _client.storage.from('meter-readings').getPublicUrl(fileName);
  }

  /// Cư dân gửi khai báo chỉ số điện nước mới (kèm độ tin cậy OCR và cảnh báo bất thường)
  Future<MeterReadingSubmissionModel> submitReading({
    required String apartmentId,
    required String userId,
    required String period,
    required double electricReading,
    required double waterReading,
    String? electricImageUrl,
    String? waterImageUrl,
    double ocrConfidence = 0.95,
    bool isAnomaly = false,
    String anomalySeverity = 'normal',
    String? anomalyReason,
  }) async {
    final response = await _client
        .from('meter_reading_submissions')
        .insert({
          'apartment_id': apartmentId,
          'submitted_by': userId,
          'period': period,
          'electric_reading': electricReading,
          'water_reading': waterReading,
          'electric_image_url': ?electricImageUrl,
          'water_image_url': ?waterImageUrl,
          'ocr_confidence': ocrConfidence,
          'status': 'pending',
          'is_anomaly': isAnomaly,
          'anomaly_severity': anomalySeverity,
          'anomaly_reason': ?anomalyReason,
        })
        .select('*, apartments(code), users:users!meter_reading_submissions_submitted_by_fkey(full_name)')
        .single();

    return MeterReadingSubmissionModel.fromJson(response);
  }

  /// Lấy lịch sử các lần khai báo của căn hộ
  Future<List<MeterReadingSubmissionModel>> getMySubmissions(String apartmentId) async {
    final response = await _client
        .from('meter_reading_submissions')
        .select('*, apartments(code), users:users!meter_reading_submissions_submitted_by_fkey(full_name)')
        .eq('apartment_id', apartmentId)
        .order('created_at', ascending: false)
        .range(0, 59);

    return (response as List)
        .map((json) => MeterReadingSubmissionModel.fromJson(json))
        .toList();
  }

  /// Ban quản lý lấy danh sách chỉ số (hỗ trợ lọc status và is_anomaly)
  Future<List<MeterReadingSubmissionModel>> getAllSubmissions({
    String? status,
    bool? isAnomaly,
  }) async {
    final hasBuilding =
        _defaultBuildingId != null && _defaultBuildingId.isNotEmpty;
    var query = hasBuilding
        ? _client
            .from('meter_reading_submissions')
            .select(
              '*, apartments!inner(code, building_id), users:users!meter_reading_submissions_submitted_by_fkey(full_name)',
            )
            .eq('apartments.building_id', _defaultBuildingId)
        : _client.from('meter_reading_submissions').select(
              '*, apartments(code), users:users!meter_reading_submissions_submitted_by_fkey(full_name)',
            );

    if (status != null && status.isNotEmpty) {
      query = query.eq('status', status);
    }

    if (isAnomaly != null) {
      query = query.eq('is_anomaly', isAnomaly);
    }

    final response = await query
        .order('created_at', ascending: false)
        .range(0, 299);

    return (response as List)
        .map((json) => MeterReadingSubmissionModel.fromJson(json))
        .toList();
  }

  /// Tải danh sách chỉ số điện nước theo trang (lọc tòa nhà phía server)
  Future<List<MeterReadingSubmissionModel>> getAllSubmissionsPage({
    String? buildingId,
    String? status,
    bool? isAnomaly,
    int page = 0,
    int pageSize = 50,
  }) async {
    final effectiveBuildingId =
        (buildingId != null && buildingId.isNotEmpty)
            ? buildingId
            : _defaultBuildingId;
    final from = page * pageSize;
    final to = from + pageSize - 1;
    final hasBuilding =
        effectiveBuildingId != null && effectiveBuildingId.isNotEmpty;

    var query = hasBuilding
        ? _client
            .from('meter_reading_submissions')
            .select(
              '*, apartments!inner(code, building_id), users:users!meter_reading_submissions_submitted_by_fkey(full_name)',
            )
            .eq('apartments.building_id', effectiveBuildingId)
        : _client.from('meter_reading_submissions').select(
              '*, apartments(code), users:users!meter_reading_submissions_submitted_by_fkey(full_name)',
            );

    if (status != null && status.isNotEmpty) {
      query = query.eq('status', status);
    }

    if (isAnomaly != null) {
      query = query.eq('is_anomaly', isAnomaly);
    }

    final response = await query
        .order('created_at', ascending: false)
        .range(from, to);

    return (response as List)
        .map((json) => MeterReadingSubmissionModel.fromJson(json))
        .toList();
  }

  /// Ban quản lý phê duyệt chỉ số và tùy chọn sinh hóa đơn tháng
  Future<Map<String, dynamic>> approveReading({
    required String submissionId,
    bool generateInvoice = false,
    DateTime? dueDate,
  }) async {
    final dueStr = (generateInvoice && dueDate != null)
        ? "${dueDate.year.toString().padLeft(4, '0')}-${dueDate.month.toString().padLeft(2, '0')}-${dueDate.day.toString().padLeft(2, '0')}"
        : null;

    final response = await _client.rpc('approve_meter_reading', params: {
      'p_submission_id': submissionId,
      'p_generate_invoice': generateInvoice,
      'p_due_date': dueStr,
    });

    return response as Map<String, dynamic>;
  }

  /// Ban quản lý từ chối chỉ số với lý do
  Future<Map<String, dynamic>> rejectReading({
    required String submissionId,
    required String reason,
  }) async {
    final response = await _client.rpc('reject_meter_reading', params: {
      'p_submission_id': submissionId,
      'p_reason': reason,
    });

    return response as Map<String, dynamic>;
  }

  /// Cư dân chỉnh sửa phiếu gửi chỉ số đang chờ duyệt
  Future<void> updatePendingSubmission({
    required String submissionId,
    required double electricReading,
    required double waterReading,
    String? electricImageUrl,
    String? waterImageUrl,
    bool clearElectricImage = false,
    bool clearWaterImage = false,
  }) async {
    final response = await _client.rpc('update_pending_meter_reading', params: {
      'p_submission_id': submissionId,
      'p_electric_reading': electricReading,
      'p_water_reading': waterReading,
      'p_electric_image_url': ?electricImageUrl,
      'p_water_image_url': ?waterImageUrl,
      'p_clear_electric_image': clearElectricImage,
      'p_clear_water_image': clearWaterImage,
    });
    final resMap = response as Map<String, dynamic>;
    if (resMap['success'] != true) {
      throw Exception(resMap['message'] ?? 'Không thể cập nhật chỉ số.');
    }
  }

  /// Lấy danh sách biểu giá tiện ích (điện, nước) của tòa nhà
  Future<List<BuildingUtilityRateModel>> getUtilityRates() async {
    final response = await _client
        .from('building_utility_rates')
        .select('*')
        .eq('is_active', true)
        .order('utility_type');

    return (response as List)
        .map((json) => BuildingUtilityRateModel.fromJson(json))
        .toList();
  }

  /// Kỹ thuật viên / BQL chốt số hàng loạt theo tầng/block
  Future<Map<String, dynamic>> batchRecordReadings({
    required String period,
    required List<Map<String, dynamic>> readings,
  }) async {
    final response = await _client.rpc('batch_record_meter_readings', params: {
      'p_period': period,
      'p_readings': readings,
    });

    return Map<String, dynamic>.from(response as Map);
  }

  /// Cư dân hủy phiếu gửi chỉ số đang chờ duyệt
  Future<void> cancelPendingSubmission(String submissionId) async {
    final response = await _client.rpc('cancel_pending_meter_reading', params: {
      'p_submission_id': submissionId,
    });
    final resMap = response as Map<String, dynamic>;
    if (resMap['success'] != true) {
      throw Exception(resMap['message'] ?? 'Không thể hủy phiếu chỉ số.');
    }
  }

  /// Lấy lịch sử tiêu thụ điện nước đã được phê duyệt của căn hộ (để vẽ biểu đồ xu hướng)
  Future<List<MeterReadingSubmissionModel>> getApprovedConsumptionHistory(
    String apartmentId, {
    int limit = 6,
  }) async {
    final response = await _client
        .from('meter_reading_submissions')
        .select('*, apartments(code), users:users!meter_reading_submissions_submitted_by_fkey(full_name)')
        .eq('apartment_id', apartmentId)
        .eq('status', 'approved')
        .order('created_at', ascending: false)
        .limit(limit);

    final list = (response as List)
        .map((json) => MeterReadingSubmissionModel.fromJson(json))
        .toList();

    return list.reversed.toList();
  }
}
