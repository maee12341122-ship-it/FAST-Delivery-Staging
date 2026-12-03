import 'dart:async';
import 'dart:convert';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import '../main.dart' show navigatorKey;
import '../screens/order_tracking_screen.dart';
import '../screens/chat_screen.dart';
import 'fcm_push_service.dart';

class NotificationService {
  static bool _isInitialized = false;
  static final Map<String, DateTime> _recentEventTimes = <String, DateTime>{};
  static String? activeChatOrderId;
  static String? currentUserRole;
  static String? currentRecipientId;

  static void Function(Map<String, dynamic> notificationItem)?
      onNotificationReceived;

  static void setActiveContext({
    required String role,
    String? recipientId,
    String? phone,
  }) {
    final cleanRole = role.trim().toLowerCase();
    currentUserRole = cleanRole;
    final cleanId = (recipientId ?? '').trim();
    final cleanPhone = _normalizePhone(phone ?? '');
    currentRecipientId =
        cleanId.isNotEmpty ? cleanId : (cleanPhone.isNotEmpty ? cleanPhone : null);
  }

  static Future<bool> _isTargetAllowed(Map<String, dynamic>? data) async {
    if (data == null || data.isEmpty) return true;
    final targetRole = (data['recipient_role'] ??
            data['recipient_type'] ??
            data['target_role'] ??
            '')
        .toString()
        .trim()
        .toLowerCase();
    final targetId = (data['recipient_id'] ??
            data['target_id'] ??
            data['courier_id'] ??
            data['customer_id'] ??
            '')
        .toString()
        .trim();

    String? activeRole = currentUserRole?.trim().toLowerCase();
    String? activeId = currentRecipientId?.trim();

    try {
      final prefs = await SharedPreferences.getInstance();
      if (activeRole == null || activeRole.isEmpty) {
        activeRole = (prefs.getString('fcm_last_role') ?? '').trim().toLowerCase();
      }
      if (activeId == null || activeId.isEmpty) {
        activeId = (prefs.getString('fcm_last_row_id') ??
                prefs.getString('fcm_last_phone') ??
                prefs.getString('userPhone') ??
                '')
            .trim();
      }
      if ((activeRole == null || activeRole.isEmpty) &&
          activeId != null &&
          activeId.isNotEmpty) {
        activeRole = 'customer';
      }
    } catch (_) {}

    if (activeRole == null || activeRole.isEmpty) return true;
    if (targetRole.isNotEmpty && targetRole != activeRole) return false;
    if (targetId.isEmpty || targetId.toLowerCase() == 'all') return true;
    if (activeRole == 'admin') return true;

    if (activeId == null || activeId.isEmpty) return true;
    if (activeRole == 'customer') {
      return _normalizePhone(targetId) == _normalizePhone(activeId);
    }
    return targetId.toLowerCase() == activeId.toLowerCase();
  }

  static int _stableNotificationId(String key) {
    var hash = 0x811c9dc5;
    for (final codeUnit in key.codeUnits) {
      hash ^= codeUnit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return hash == 0 ? 1 : hash;
  }

  static String _normalizePhone(String phone) {
    var clean = phone.trim().replaceAll(RegExp(r'[^0-9]'), '');
    if (clean.startsWith('00967') && clean.length > 9) {
      clean = clean.substring(5);
    }
    if (clean.startsWith('967') && clean.length > 9) clean = clean.substring(3);
    if (clean.startsWith('0') && clean.length > 9) clean = clean.substring(1);
    return clean;
  }

  static String? _extractOrderIdFromMap(
      Map<dynamic, dynamic>? data, String fullText) {
    if (data != null) {
      final rawId = (data['order_id'] ?? data['related_id'] ?? data['orderId'])
          ?.toString()
          .trim();
      if (rawId != null && rawId.isNotEmpty) {
        return rawId;
      }
    }
    return _extractOrderIdFromText(fullText);
  }

  // مفتاح موحّد لمنع تكرار نفس الإشعار عبر القنوات المختلفة خلال نافذة زمنية
  static String buildUnifiedDedupeKey({
    required String title,
    required String body,
    String? orderId,
    String? eventType,
    String? dedupeKey,
  }) {
    final explicit = (dedupeKey ?? '').trim();
    if (explicit.isNotEmpty) {
      final parts = explicit.split('|').map((e) => e.trim()).toList();
      // إذا كان المفتاح بصيغة مسبقة مثل bg|... أو msg|... نستخدمه مباشرة
      if (parts.length >= 2 &&
          const {'bg', 'fg', 'msg', 'chat', 'id', 'local'}
              .contains(parts.first.toLowerCase())) {
        return explicit;
      }
    }
    final t = title.trim();
    final b = body.trim();
    final o = (orderId ?? '').trim();
    final ev = (eventType ?? '').trim().toLowerCase();
    if (ev.contains('chat') || ev.contains('message') || t.contains('رسالة')) {
      return 'chat|$o|$t|$b';
    }
    return 'notif|$o|$ev|$t|$b';
  }

  static bool _isDuplicateEvent(String key) {
    final clean = key.trim();
    if (clean.isEmpty) return false;
    if (FcmPushService.isDuplicateKey(clean)) {
      return true;
    }
    final now = DateTime.now();
    _recentEventTimes.removeWhere(
      (_, ts) => now.difference(ts).inSeconds > 60,
    );
    if (_recentEventTimes.containsKey(clean)) {
      return true;
    }
    _recentEventTimes[clean] = now;
    return false;
  }

  static void recordExternalNotification({
    required String? title,
    required String? body,
    String? messageId,
    Map<String, dynamic>? additionalData,
  }) {
    unawaited(() async {
      final allowed = await _isTargetAllowed(additionalData);
      if (!allowed) return;

      final cleanTitle = (title ?? '').trim();
      final cleanBody = (body ?? '').trim();
      if (cleanTitle.isEmpty && cleanBody.isEmpty) return;

      final orderId = _extractOrderIdFromMap(
        additionalData,
        '$cleanTitle $cleanBody',
      );
      final eventType = (additionalData?['event_type'] ??
              additionalData?['type'] ??
              '')
          .toString()
          .trim();

      final dedupeKey = buildUnifiedDedupeKey(
        title: cleanTitle,
        body: cleanBody,
        orderId: orderId,
        eventType: eventType,
      );
      if (_isDuplicateEvent(dedupeKey)) return;

      final item = <String, dynamic>{
        'title': cleanTitle.isNotEmpty ? cleanTitle : 'إشعار جديد',
        'body': cleanBody,
        'time': DateTime.now().toIso8601String(),
        'is_read': false,
        'dedupe_key': dedupeKey,
        if (messageId != null && messageId.trim().isNotEmpty)
          'message_id': messageId.trim(),
        if (orderId != null && orderId.isNotEmpty) 'order_id': orderId,
        if (additionalData != null && additionalData.isNotEmpty)
          'additionalData': additionalData,
      };

      if (onNotificationReceived != null) {
        try {
          onNotificationReceived!(item);
        } catch (e) {
          debugPrint('⚠️ خطأ في تمرير الإشعار الخارجي لقائمة الإشعارات: $e');
        }
      }
    }());
  }

  static Future<void> loginUser(String? userId) async {
    try {
      final cleanId = (userId ?? '').trim();
      if (cleanId.isNotEmpty) {
        await FcmPushService.getTokenSafe();
      }
    } catch (e) {
      debugPrint('⚠️ تعذر تحديث جلسة FCM loginUser: $e');
    }
  }

  static Future<void> initialize({
    void Function(String playerId)? onPlayerIdChanged,
    void Function(Map<String, dynamic> notificationItem)? onExternalNotification,
  }) async {
    if (onExternalNotification != null) {
      onNotificationReceived = onExternalNotification;
    }
    if (_isInitialized) return;
    _isInitialized = true;

    try {
      if (Firebase.apps.isEmpty) {
        await Firebase.initializeApp();
      }

      await FcmPushService.ensureLocalNotificationsInitialized(
        onLocalPayloadTap: (rawPayload) {
          debugPrint('🚀 [النقر على الإشعار المحلي]: $rawPayload');
          handleNotificationNavigationFromPayload(rawPayload);
        },
      );

      debugPrint('🟢 تم تهيئة الإشعارات المحلية بنجاح دون تضارب مستمعات');
    } catch (e) {
      _isInitialized = false;
      debugPrint('⚠️ خطأ في تهيئة الإشعارات المحلية: $e');
    }
  }

  static void handleNotificationNavigationFromPayload(String rawPayload) {
    try {
      final decoded = jsonDecode(rawPayload);
      if (decoded is Map) {
        handleNotificationNavigationFromMap(
          Map<String, dynamic>.from(decoded),
        );
        return;
      }
    } catch (_) {}
    navigateToOrderTracking(rawPayload);
  }

  static void handleNotificationNavigationFromMap(
    Map<String, dynamic> data, {
    String fallbackText = '',
  }) {
    final type = (data['type'] ?? data['event_type'] ?? data['screen'] ?? '')
        .toString()
        .toLowerCase();
    final orderId = _extractOrderIdFromMap(data, fallbackText);
    final chatId = (data['chat_id'] ?? data['chatId'] ?? data['room_id'])
        ?.toString()
        .trim();

    if ((type.contains('chat') ||
            type.contains('message') ||
            (chatId != null && chatId.isNotEmpty)) &&
        ((orderId != null && orderId.isNotEmpty) ||
            (chatId != null && chatId.isNotEmpty))) {
      final targetOrderId =
          (orderId != null && orderId.isNotEmpty) ? orderId : chatId!;
      if (activeChatOrderId == targetOrderId) return;

      if (navigatorKey.currentState != null) {
        navigatorKey.currentState!.push(
          MaterialPageRoute(
            builder: (_) => ChatScreen(
              orderId: targetOrderId,
              userRole: (currentUserRole ??
                      data['recipient_type'] ??
                      data['recipient_role'] ??
                      data['user_role'] ??
                      'customer')
                  .toString(),
              targetChat:
                  (data['target_chat'] ?? 'unified_order_chat').toString(),
            ),
          ),
        );
      }
      return;
    }

    if (orderId != null && orderId.isNotEmpty) {
      navigateToOrderTracking(orderId);
    }
  }

  static Future<String?> requestPermissionAndFetchToken() async {
    return await FcmPushService.getTokenSafe();
  }

  static Future<String?> getFcmTokenSafe({int retries = 3}) async {
    return await FcmPushService.getTokenSafe(retries: retries);
  }

  static void navigateToOrderTracking(String orderId) {
    if (navigatorKey.currentState != null) {
      navigatorKey.currentState!.push(
        MaterialPageRoute(
          builder: (context) => OrderTrackingScreen(orderIdParam: orderId),
        ),
      );
    }
  }

  static String? _extractOrderIdFromText(String text) {
    final RegExp regExp = RegExp(r'(?:طلب|#)\s*(\d+)');
    final match = regExp.firstMatch(text);
    if (match != null && match.groupCount >= 1) {
      return match.group(1);
    }
    return null;
  }

  static Future<void> saveUserPlayerId(
    String userId,
    String tableName, {
    String? identifierValue,
  }) async {
    try {
      final String? fcmToken = await FcmPushService.getTokenSafe();
      if (fcmToken == null || fcmToken.isEmpty) return;

      final client = Supabase.instance.client;
      final cleanTable = tableName.trim();
      final cleanId = userId.trim();

      if (cleanTable == 'admins') {
        currentUserRole = 'admin';
        final intAdminId = int.tryParse(cleanId);
        if (intAdminId != null) {
          currentRecipientId = intAdminId.toString();
          await FcmPushService.syncTokenForCurrentUser(
            role: 'admin',
            rowId: intAdminId,
            explicitToken: fcmToken,
          );
        } else if (identifierValue != null &&
            identifierValue.trim().isNotEmpty) {
          final idVal = identifierValue.trim().toLowerCase();
          final usernameVal =
              idVal.contains('@') ? idVal.split('@').first : idVal;
          final rows = await client
              .from('admins')
              .select('id')
              .eq('username', usernameVal)
              .limit(1);
          if (rows.isNotEmpty) {
            currentRecipientId = rows.first['id'].toString();
            await FcmPushService.syncTokenForCurrentUser(
              role: 'admin',
              rowId: rows.first['id'],
              explicitToken: fcmToken,
            );
          }
        }
      } else if (cleanTable == 'couriers') {
        currentUserRole = 'courier';
        currentRecipientId = cleanId;
        final authUser = client.auth.currentUser;
        if (authUser != null && cleanId == authUser.id) {
          final rows = await client
              .from('couriers')
              .select('id')
              .eq('auth_user_id', authUser.id)
              .limit(1);
          if (rows.isNotEmpty) {
            currentRecipientId = rows.first['id'].toString();
            await FcmPushService.syncTokenForCurrentUser(
              role: 'courier',
              rowId: rows.first['id'],
              explicitToken: fcmToken,
            );
          }
        } else {
          final intCourierId = int.tryParse(cleanId);
          final filterId = intCourierId ?? cleanId;
          await FcmPushService.syncTokenForCurrentUser(
            role: 'courier',
            rowId: filterId,
            explicitToken: fcmToken,
          );
        }
      } else if (cleanTable == 'customers') {
        currentUserRole = 'customer';
        final normalizedPhone = _normalizePhone(cleanId);
        currentRecipientId =
            normalizedPhone.isNotEmpty ? normalizedPhone : cleanId;
        if (normalizedPhone.isNotEmpty) {
          await FcmPushService.syncTokenForCurrentUser(
            role: 'customer',
            phone: normalizedPhone,
            explicitToken: fcmToken,
          );
        } else {
          await FcmPushService.syncTokenForCurrentUser(
            role: 'customer',
            rowId: cleanId,
            explicitToken: fcmToken,
          );
        }
      }
    } catch (e) {
      debugPrint('⚠️ خطأ في حفظ FCM Token في Supabase: $e');
    }
  }

  static Future<void> clearUserFcmToken({
    String? role,
    dynamic rowId,
    String? phone,
  }) async {
    currentUserRole = null;
    currentRecipientId = null;
    await FcmPushService.clearTokenForCurrentUser(
      role: role,
      rowId: rowId,
      phone: phone,
    );
  }

  static Future<void> sendNotificationToUser({
    List<String>? playerIds,
    String? targetPlayerId,
    required String title,
    required String body,
    dynamic orderId,
    String? eventType,
    Map<String, dynamic>? additionalData,
  }) async {
    try {
      final tokens = <String>[
        if (playerIds != null) ...playerIds,
        if (targetPlayerId != null && targetPlayerId.trim().isNotEmpty)
          targetPlayerId.trim(),
      ];

      if (tokens.isEmpty) {
        debugPrint('⚠️ لا توجد FCM tokens صالحة للإرسال.');
        return;
      }

      final payload = <String, dynamic>{
        if (additionalData != null) ...additionalData,
        if (orderId != null && orderId.toString().trim().isNotEmpty)
          'order_id': orderId.toString().trim(),
      };

      await FcmPushService.sendPushToTokens(
        tokens: tokens,
        title: title,
        body: body,
        eventType: eventType ?? 'general',
        data: payload,
      );
      debugPrint('✅ تم استدعاء دالة الإشعارات بنجاح (${tokens.length} توكن)');
    } catch (e) {
      debugPrint('❌ خطأ أثناء إرسال الإشعار عبر الدالة: $e');
    }
  }

  static Future<void> showLocalNotification(
    String title,
    String body, {
    String? payload,
    String? dedupeKey,
    Map<String, dynamic>? metaData,
  }) async {
    final allowed = await _isTargetAllowed(metaData);
    if (!allowed) return;

    final cleanTitle = title.trim();
    final cleanBody = body.trim();
    final extractedOrderId =
        payload?.trim().isNotEmpty == true
            ? payload!.trim()
            : _extractOrderIdFromText('$cleanTitle $cleanBody');

    final isChat = cleanTitle.contains('رسالة') ||
        (dedupeKey?.toLowerCase().contains('chat') ?? false);
    if (isChat &&
        extractedOrderId != null &&
        activeChatOrderId == extractedOrderId) {
      return;
    }

    final eventType =
        (metaData?['event_type'] ?? metaData?['type'] ?? '').toString();
    final key = buildUnifiedDedupeKey(
      title: cleanTitle,
      body: cleanBody,
      orderId: extractedOrderId,
      eventType: isChat ? 'chat_message' : eventType,
      dedupeKey: dedupeKey,
    );
    if (_isDuplicateEvent(key)) return;

    try {
      await FcmPushService.ensureLocalNotificationsInitialized(
        onLocalPayloadTap: (rawPayload) {
          handleNotificationNavigationFromPayload(rawPayload);
        },
      );

      final AndroidNotificationDetails androidPlatformChannelSpecifics =
          AndroidNotificationDetails(
        FcmPushService.highImportanceChannel.id,
        FcmPushService.highImportanceChannel.name,
        channelDescription: FcmPushService.highImportanceChannel.description,
        icon: '@drawable/ic_stat_notification',
        importance: Importance.max,
        priority: Priority.high,
        playSound: true,
        enableVibration: true,
        tag: key,
      );

      const DarwinNotificationDetails iOSPlatformChannelSpecifics =
          DarwinNotificationDetails(
        presentSound: true,
        presentAlert: true,
        presentBadge: true,
      );

      final NotificationDetails platformChannelSpecifics = NotificationDetails(
        android: androidPlatformChannelSpecifics,
        iOS: iOSPlatformChannelSpecifics,
      );

      final String? payloadJson = extractedOrderId != null
          ? jsonEncode({
              'order_id': extractedOrderId,
              if (metaData != null) ...metaData,
              if (isChat) 'type': 'chat_message',
              if (isChat) 'chat_id': extractedOrderId,
            })
          : null;

      await FcmPushService.localNotificationsPlugin.show(
        _stableNotificationId(key),
        cleanTitle,
        cleanBody,
        platformChannelSpecifics,
        payload: payloadJson,
      );
    } catch (e) {
      debugPrint('❌ خطأ في إظهار الإشعار المحلي: $e');
    }
  }

  static Future<void> sendChatMessageNotification({
    required String targetPlayerId,
    required String senderName,
    required String messageBody,
    String? orderId,
  }) async {
    await sendNotificationToUser(
      targetPlayerId: targetPlayerId,
      title: 'رسالة جديدة من $senderName 💬',
      body: messageBody,
      orderId: orderId,
      eventType: 'chat_message',
      additionalData: {
        'type': 'chat_message',
        if (orderId != null && orderId.isNotEmpty) 'order_id': orderId,
        if (orderId != null && orderId.isNotEmpty) 'chat_id': orderId,
      },
    );
  }
}
