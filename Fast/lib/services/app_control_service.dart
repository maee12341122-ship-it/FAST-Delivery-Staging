import 'package:supabase_flutter/supabase_flutter.dart';

class AppRuntimeControl {
  final bool maintenanceEnabled;
  final bool maintenanceActive;
  final String maintenanceMessage;
  final DateTime? startsAt;
  final DateTime? endsAt;
  final DateTime? serverNow;
  final DateTime? updatedAt;

  const AppRuntimeControl({
    required this.maintenanceEnabled,
    required this.maintenanceActive,
    required this.maintenanceMessage,
    this.startsAt,
    this.endsAt,
    this.serverNow,
    this.updatedAt,
  });

  factory AppRuntimeControl.fromJson(Map<String, dynamic> json) {
    DateTime? parseDate(dynamic value) {
      if (value == null || value.toString().trim().isEmpty) return null;
      return DateTime.tryParse(value.toString())?.toUtc();
    }

    final enabled = json['maintenance_enabled'] == true;
    final starts = parseDate(json['maintenance_starts_at']);
    final ends = parseDate(json['maintenance_ends_at']);
    final serverTime = parseDate(json['server_now']) ?? DateTime.now().toUtc();
    final computedActive = isMaintenanceActiveAt(
      enabled: enabled,
      startsAt: starts,
      endsAt: ends,
      now: serverTime,
    );

    return AppRuntimeControl(
      maintenanceEnabled: enabled,
      maintenanceActive: json['maintenance_active'] is bool
          ? json['maintenance_active'] as bool
          : computedActive,
      maintenanceMessage: (json['maintenance_message'] ??
              'التطبيق متوقف مؤقتاً لإجراء أعمال الصيانة والتحسين.')
          .toString(),
      startsAt: starts,
      endsAt: ends,
      serverNow: serverTime,
      updatedAt: parseDate(json['updated_at']),
    );
  }

  static bool isMaintenanceActiveAt({
    required bool enabled,
    required DateTime? startsAt,
    required DateTime? endsAt,
    required DateTime now,
  }) {
    if (!enabled) return false;
    final current = now.toUtc();
    final start = startsAt?.toUtc();
    final end = endsAt?.toUtc();
    if (start != null && current.isBefore(start)) return false;
    if (end != null && !current.isBefore(end)) return false;
    return true;
  }
}

class AppControlService {
  AppControlService._();

  /// Customer access is denied until a valid server state is verified.
  /// Administrators and the explicit admin-login route remain available.
  static bool shouldBlockCustomerAccess({
    required bool isAdmin,
    required bool adminLoginRouteAllowed,
    required AppRuntimeControl? control,
  }) {
    return !isAdmin &&
        !adminLoginRouteAllowed &&
        (control == null || control.maintenanceActive);
  }

  static final SupabaseClient _client = Supabase.instance.client;

  static Future<AppRuntimeControl> fetch() async {
    final dynamic response = await _client
        .rpc('get_app_runtime_control')
        .timeout(const Duration(seconds: 12));

    if (response is Map) {
      return AppRuntimeControl.fromJson(
        Map<String, dynamic>.from(response),
      );
    }
    if (response is List && response.isNotEmpty && response.first is Map) {
      return AppRuntimeControl.fromJson(
        Map<String, dynamic>.from(response.first as Map),
      );
    }
    throw const FormatException('تعذر قراءة حالة التطبيق من الخادم.');
  }

  static Future<AppRuntimeControl> updateMaintenance({
    required bool enabled,
    required String message,
    DateTime? startsAt,
    DateTime? endsAt,
  }) async {
    final dynamic response = await _client.rpc(
      'admin_update_app_runtime_control',
      params: {
        'p_enabled': enabled,
        'p_message': message.trim(),
        'p_starts_at': startsAt?.toUtc().toIso8601String(),
        'p_ends_at': endsAt?.toUtc().toIso8601String(),
      },
    ).timeout(const Duration(seconds: 20));

    if (response is Map) {
      return AppRuntimeControl.fromJson(
        Map<String, dynamic>.from(response),
      );
    }
    throw const FormatException('لم يستلم التطبيق تأكيد تحديث حالة الصيانة.');
  }

  static Future<List<Map<String, dynamic>>> fetchBroadcastHistory() async {
    final dynamic response = await _client
        .rpc('admin_list_broadcasts')
        .timeout(const Duration(seconds: 15));

    if (response is List) {
      return response
          .whereType<Map>()
          .map((row) => Map<String, dynamic>.from(row))
          .toList();
    }
    return const <Map<String, dynamic>>[];
  }

  static Future<int> sendBroadcast({
    required String audience,
    required String title,
    required String body,
  }) async {
    final dynamic response = await _client.rpc(
      'admin_send_broadcast',
      params: {
        'p_audience': audience,
        'p_title': title.trim(),
        'p_body': body.trim(),
      },
    ).timeout(const Duration(seconds: 30));

    if (response is Map) {
      final data = Map<String, dynamic>.from(response);
      return int.tryParse((data['recipient_count'] ?? 0).toString()) ?? 0;
    }
    throw const FormatException('لم يستلم التطبيق نتيجة إرسال الإشعار.');
  }
}
