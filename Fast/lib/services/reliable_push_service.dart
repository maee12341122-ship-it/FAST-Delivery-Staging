import 'dart:async';
import 'dart:convert';
import 'dart:ui';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'fcm_push_service.dart';

String _normalizeDigits(String phone) {
  var d = phone.replaceAll(RegExp(r'[^0-9]'), '');
  if (d.startsWith('00967') && d.length > 9) d = d.substring(5);
  if (d.startsWith('967') && d.length > 9) d = d.substring(3);
  if (d.startsWith('0') && d.length > 9) d = d.substring(1);
  return d.trim();
}

int _notifId(String key) {
  var hash = 0x811c9dc5;
  for (final c in key.codeUnits) {
    hash ^= c;
    hash = (hash * 0x01000193) & 0x7fffffff;
  }
  return hash == 0 ? 1 : hash;
}

@pragma('vm:entry-point')
Future<void> onBgServiceStart(ServiceInstance service) async {
  DartPluginRegistrant.ensureInitialized();

  final localPlugin = FlutterLocalNotificationsPlugin();
  const androidInit =
      AndroidInitializationSettings('@drawable/ic_stat_notification');
  await localPlugin.initialize(const InitializationSettings(android: androidInit));

  final androidImpl = localPlugin.resolvePlatformSpecificImplementation<
      AndroidFlutterLocalNotificationsPlugin>();
  await androidImpl?.createNotificationChannel(kFastHighImportanceChannel);

  service.on('stopService').listen((_) {
    service.stopSelf();
  });

  final client = http.Client();

  Timer.periodic(const Duration(seconds: 10), (_) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();

      final restUrl = (prefs.getString('sb_rest_url') ?? '').trim();
      final anonKey = (prefs.getString('sb_anon_key') ?? '').trim();
      if (restUrl.isEmpty || anonKey.isEmpty) return;

      var role = (prefs.getString('fcm_last_role') ?? '').trim().toLowerCase();
      final rowId = (prefs.getString('fcm_last_row_id') ?? '').trim();
      final phone = _normalizeDigits(
        prefs.getString('fcm_last_phone') ?? prefs.getString('userPhone') ?? '',
      );

      if (role.isEmpty && phone.isNotEmpty) role = 'customer';
      if (role.isEmpty) return;
      if (role != 'admin' && rowId.isEmpty && phone.isEmpty) return;

      final queryParams = <String, String>{
        'select':
            'id,recipient_role,recipient_id,title,body,order_id,event_type,dedupe_key,created_at',
        'recipient_role': 'eq.$role',
        'is_read': 'eq.false',
        'order': 'created_at.desc',
        'limit': '15',
      };

      if (role == 'customer' && phone.isNotEmpty) {
        queryParams['or'] =
            '(recipient_id.eq.$phone,recipient_id.eq.+967$phone,recipient_id.eq.0$phone)';
      } else if (role == 'courier') {
        final ids = <String>{if (rowId.isNotEmpty) rowId};
        final cJson = prefs.getString('courierSessionJson') ?? '';
        if (cJson.isNotEmpty) {
          try {
            final map = jsonDecode(cJson);
            if (map is Map && (map['name'] ?? '').toString().trim().isNotEmpty) {
              ids.add(map['name'].toString().trim());
            }
          } catch (_) {}
        }
        if (ids.length == 1) {
          queryParams['recipient_id'] = 'eq.${ids.first}';
        } else if (ids.length > 1) {
          queryParams['or'] =
              '(${ids.map((e) => 'recipient_id.eq.$e').join(',')})';
        }
      }

      final uri = Uri.parse('$restUrl/notifications')
          .replace(queryParameters: queryParams);

      final res = await client.get(
        uri,
        headers: {
          'apikey': anonKey,
          'Authorization': 'Bearer $anonKey',
          'Accept': 'application/json',
        },
      ).timeout(const Duration(seconds: 8));

      if (res.statusCode < 200 || res.statusCode >= 300) return;
      final list = jsonDecode(res.body);
      if (list is! List || list.isEmpty) return;

      final shownIds =
          (prefs.getStringList('bg_shown_notif_ids') ?? <String>[]).toSet();
      var updated = false;

      for (final raw in list.reversed) {
        if (raw is! Map) continue;
        final id = (raw['id'] ?? '').toString().trim();
        final dedupe = (raw['dedupe_key'] ?? '').toString().trim();
        final uniqueKey = id.isNotEmpty ? 'id_$id' : 'dk_$dedupe';
        if (uniqueKey.length <= 3 || shownIds.contains(uniqueKey)) continue;

        final title = (raw['title'] ?? '').toString().trim();
        final body = (raw['body'] ?? '').toString().trim();
        final orderId = (raw['order_id'] ?? '').toString().trim();
        if (title.isEmpty && body.isEmpty) continue;

        shownIds.add(uniqueKey);
        updated = true;

        final tag = dedupe.isNotEmpty ? dedupe : uniqueKey;
        await localPlugin.show(
          _notifId(tag),
          title.isNotEmpty ? title : 'إشعار جديد 🔔',
          body,
          NotificationDetails(
            android: AndroidNotificationDetails(
              kFastHighImportanceChannel.id,
              kFastHighImportanceChannel.name,
              channelDescription: kFastHighImportanceChannel.description,
              icon: '@drawable/ic_stat_notification',
              importance: Importance.max,
              priority: Priority.high,
              playSound: true,
              enableVibration: true,
              tag: tag,
            ),
          ),
          payload: orderId.isNotEmpty ? orderId : null,
        );
      }

      if (updated) {
        final trimmed = shownIds.toList();
        if (trimmed.length > 250) {
          trimmed.removeRange(0, trimmed.length - 250);
        }
        await prefs.setStringList('bg_shown_notif_ids', trimmed);
      }
    } catch (_) {}
  });
}

class ReliablePushService {
  static bool _initialized = false;

  static Future<void> initialize() async {
    try {
      await Future.delayed(const Duration(seconds: 2));

      final supabase = Supabase.instance.client;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('sb_rest_url', supabase.rest.url);
      final key = supabase.rest.headers['apikey'] ??
          supabase.headers['apikey'] ??
          '';
      if (key.isNotEmpty) {
        await prefs.setString('sb_anon_key', key);
      }

      if (_initialized) return;
      _initialized = true;

      final localPlugin = FlutterLocalNotificationsPlugin();
      const androidInit =
          AndroidInitializationSettings('@drawable/ic_stat_notification');
      await localPlugin
          .initialize(const InitializationSettings(android: androidInit));
      final androidImpl = localPlugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
      await androidImpl?.createNotificationChannel(kFastHighImportanceChannel);

      final service = FlutterBackgroundService();
      await service.configure(
        androidConfiguration: AndroidConfiguration(
          onStart: onBgServiceStart,
          autoStart: true,
          autoStartOnBoot: false,
          isForegroundMode: true,
          notificationChannelId: kFastHighImportanceChannel.id,
          initialNotificationTitle: 'Fast Delivery',
          initialNotificationContent: 'متصل لاستقبال الإشعارات الفورية',
          foregroundServiceNotificationId: 88991,
        ),
        iosConfiguration: IosConfiguration(
          autoStart: true,
          onForeground: onBgServiceStart,
        ),
      );
      await service.startService();
    } catch (_) {}
  }
}
