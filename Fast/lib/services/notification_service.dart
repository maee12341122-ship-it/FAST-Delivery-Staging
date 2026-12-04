import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../main.dart';
import '../screens/chat_screen.dart';
import '../screens/home_screen.dart';
import '../screens/notifications_screen.dart';
import '../screens/order_tracking_screen.dart';
import '../screens/courier_screen.dart';
import '../screens/admin_screen.dart';

class NotificationService {
  static final FlutterLocalNotificationsPlugin _notificationsPlugin =
      FlutterLocalNotificationsPlugin();

  static bool _isInitialized = false;
  static void Function(Map<String, dynamic> notification)?
      _onExternalNotification;
  static final Set<String> _recentDedupeKeys = <String>{};
  static const int _maxRecentDedupeKeys = 300;
  static int _syntheticNotificationCounter = 100000;

  // الخصائص والحالات المشتركة المستخدمة في التطبيق والشاشات والمزود
  static String? activeChatOrderId;
  static String? currentUserRole;
  static String? activeUserPhone;
  static String? activeUserRole;
  static String? activeRecipientId;
  static String? activeCourierName;
  static String? activeCourierId;
  static bool isAdminActive = false;

  static const AndroidNotificationChannel _defaultChannel =
      AndroidNotificationChannel(
    'fast_high_importance_channel',
    'تنبيهات تطبيق FAST',
    description: 'إشعارات الطلبات والمحادثات والتسعير وحالة التوصيل',
    importance: Importance.max,
    playSound: true,
    enableVibration: true,
    showBadge: true,
  );

  static void setActiveContext({
    String? phone,
    String? role,
    String? recipientId,
    String? courierName,
    String? courierId,
    bool? isAdmin,
  }) {
    if (phone != null) activeUserPhone = phone;
    if (role != null) {
      activeUserRole = role;
      currentUserRole = role;
    }
    if (recipientId != null) activeRecipientId = recipientId;
    if (courierName != null) activeCourierName = courierName;
    if (courierId != null) activeCourierId = courierId;
    if (isAdmin != null) isAdminActive = isAdmin;
  }

  static Future<void> requestPermissionAndFetchToken() async {
    if (!_isInitialized) {
      await initialize();
      return;
    }
    final androidPlugin =
        _notificationsPlugin.resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
    if (androidPlugin != null) {
      await androidPlugin.createNotificationChannel(_defaultChannel);
      await androidPlugin.requestNotificationsPermission();
    }
  }

  static Future<void> initialize({
    void Function(Map<String, dynamic> notification)? onExternalNotification,
  }) async {
    if (onExternalNotification != null) {
      _onExternalNotification = onExternalNotification;
    }

    if (_isInitialized) {
      return;
    }

    const AndroidInitializationSettings androidSettings =
        AndroidInitializationSettings('@mipmap/ic_launcher');

    const DarwinInitializationSettings darwinSettings =
        DarwinInitializationSettings(
      requestAlertPermission: true,
      requestBadgePermission: true,
      requestSoundPermission: true,
    );

    const InitializationSettings initSettings = InitializationSettings(
      android: androidSettings,
      iOS: darwinSettings,
    );

    await _notificationsPlugin.initialize(
      initSettings,
      onDidReceiveNotificationResponse: _onNotificationResponse,
      onDidReceiveBackgroundNotificationResponse:
          _onBackgroundNotificationResponse,
    );

    final androidPlugin =
        _notificationsPlugin.resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
    if (androidPlugin != null) {
      await androidPlugin.createNotificationChannel(_defaultChannel);
      await androidPlugin.requestNotificationsPermission();
    }

    _isInitialized = true;
  }

  @pragma('vm:entry-point')
  static void _onBackgroundNotificationResponse(
      NotificationResponse response) {
    _handleNotificationPayloadString(response.payload);
  }

  static void _onNotificationResponse(NotificationResponse response) {
    _handleNotificationPayloadString(response.payload);
  }

  static void _handleNotificationPayloadString(String? payloadStr) {
    if (payloadStr == null || payloadStr.trim().isEmpty) {
      _pushSafely(
        MaterialPageRoute(
          builder: (_) => const NotificationsScreen(),
        ),
      );
      return;
    }

    try {
      final decoded = jsonDecode(payloadStr);
      if (decoded is Map) {
        handleNotificationNavigationFromMap(
          Map<String, dynamic>.from(decoded),
        );
        return;
      }
    } catch (_) {}

    final extractedOrderId = _extractOrderIdFromText(payloadStr);
    if (extractedOrderId != null && extractedOrderId.isNotEmpty) {
      _pushSafely(
        MaterialPageRoute(
          builder: (_) => const HomeScreen(initialTabIndex: 2),
        ),
      );
    } else {
      _pushSafely(
        MaterialPageRoute(
          builder: (_) => const NotificationsScreen(),
        ),
      );
    }
  }

  static bool _isDuplicateKey(String? key) {
    if (key == null || key.trim().isEmpty) return false;
    final cleanKey = key.trim();
    if (_recentDedupeKeys.contains(cleanKey)) {
      return true;
    }
    _recentDedupeKeys.add(cleanKey);
    if (_recentDedupeKeys.length > _maxRecentDedupeKeys) {
      _recentDedupeKeys.remove(_recentDedupeKeys.first);
    }
    return false;
  }

  static String? _extractOrderIdFromText(String text) {
    if (text.trim().isEmpty) return null;
    final patterns = [
      RegExp(r'(?:طلب|الطلب|رقم\s*الطلب|#)\s*[:\-]?\s*(\d+)'),
      RegExp(r'\border[_\s-]*(?:id|#)?\s*[:\-=]?\s*(\d+)',
          caseSensitive: false),
    ];
    for (final pattern in patterns) {
      final match = pattern.firstMatch(text);
      if (match != null && match.groupCount >= 1) {
        final id = match.group(1)?.trim();
        if (id != null && id.isNotEmpty) {
          return id;
        }
      }
    }
    return null;
  }

  static int _resolveNotificationId(Map<String, dynamic> map) {
    final rawId = map['id'] ?? map['notification_id'] ?? map['order_id'];
    if (rawId != null) {
      final parsed = int.tryParse(rawId.toString().trim());
      if (parsed != null && parsed > 0) {
        return parsed.abs() % 2147483600;
      }
    }
    _syntheticNotificationCounter = (_syntheticNotificationCounter + 1) % 2000000000;
    return _syntheticNotificationCounter;
  }

  static Future<void> showLocalNotification([
    String? positionalTitle,
    String? positionalBody,
    Object? payload,
    String? dedupeKey,
  ]) async {
    await _showNotificationInternal(
      title: positionalTitle,
      body: positionalBody,
      payload: payload,
      dedupeKey: dedupeKey,
    );
  }

  static Future<void> showLocalNotificationNamed({
    String? title,
    String? body,
    Object? payload,
    String? dedupeKey,
  }) async {
    await _showNotificationInternal(
      title: title,
      body: body,
      payload: payload,
      dedupeKey: dedupeKey,
    );
  }

  static Future<void> _showNotificationInternal({
    String? title,
    String? body,
    Object? payload,
    String? dedupeKey,
  }) async {
    final resolvedTitle = (title ?? 'تنبيه جديد 🔔').trim();
    final resolvedBody = (body ?? '').trim();

    if (!_isInitialized) {
      await initialize();
    }

    Map<String, dynamic>? payloadMap;
    if (payload is Map) {
      payloadMap = Map<String, dynamic>.from(payload);
    } else if (payload is String && payload.trim().isNotEmpty) {
      final rawText = payload.trim();
      try {
        final decoded = jsonDecode(rawText);
        if (decoded is Map) {
          payloadMap = Map<String, dynamic>.from(decoded);
        }
      } catch (_) {}
      final maybeOrderId = _extractOrderIdFromText(rawText);
      payloadMap = <String, dynamic>{
        ...?payloadMap,
        if (maybeOrderId != null && maybeOrderId.isNotEmpty)
          'order_id': maybeOrderId,
        'raw_payload': rawText,
      };
    }

    final resolvedDedupe = dedupeKey ??
        payloadMap?['dedupe_key']?.toString() ??
        payloadMap?['id']?.toString();
    if (_isDuplicateKey(resolvedDedupe)) {
      return;
    }

    final Map<String, dynamic> normalizedPayload = <String, dynamic>{
      'title': resolvedTitle,
      'body': resolvedBody,
      if (payloadMap != null) ...payloadMap,
      if (resolvedDedupe != null && resolvedDedupe.isNotEmpty)
        'dedupe_key': resolvedDedupe,
    };

    final extractedOrderId = (normalizedPayload['order_id'] ??
            normalizedPayload['orderId'] ??
            normalizedPayload['related_id'] ??
            '')
        .toString()
        .trim();
    if (extractedOrderId.isEmpty) {
      final fromText = _extractOrderIdFromText('$resolvedTitle $resolvedBody');
      if (fromText != null && fromText.isNotEmpty) {
        normalizedPayload['order_id'] = fromText;
      }
    }

    const AndroidNotificationDetails androidDetails = AndroidNotificationDetails(
      'fast_high_importance_channel',
      'تنبيهات تطبيق FAST',
      channelDescription: 'إشعارات الطلبات والمحادثات والتسعير وحالة التوصيل',
      importance: Importance.max,
      priority: Priority.high,
      playSound: true,
      enableVibration: true,
      showWhen: true,
      icon: '@mipmap/ic_launcher',
    );

    const DarwinNotificationDetails darwinDetails = DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
    );

    const NotificationDetails details = NotificationDetails(
      android: androidDetails,
      iOS: darwinDetails,
    );

    final notificationId = _resolveNotificationId(normalizedPayload);

    await _notificationsPlugin.show(
      notificationId,
      resolvedTitle,
      resolvedBody,
      details,
      payload: jsonEncode(normalizedPayload),
    );

    _onExternalNotification?.call({
      'id': notificationId,
      'title': resolvedTitle,
      'body': resolvedBody,
      'message': resolvedBody,
      'order_id': normalizedPayload['order_id'],
      'type': normalizedPayload['type'] ?? normalizedPayload['event_type'],
      'additionalData': normalizedPayload,
      if (resolvedDedupe != null && resolvedDedupe.isNotEmpty)
        'dedupe_key': resolvedDedupe,
    });
  }

  static void handleNotificationNavigationFromMap(
      Map<String, dynamic> notification) {
    final Map<String, dynamic> nestedData = <String, dynamic>{};
    for (final nestedKey in ['data', 'additionalData', 'payload']) {
      final nestedVal = notification[nestedKey];
      if (nestedVal is Map) {
        nestedData.addAll(Map<String, dynamic>.from(nestedVal));
      }
    }

    final Map<String, dynamic> merged = <String, dynamic>{
      ...notification,
      ...nestedData,
    };

    final String title = (merged['title'] ?? '').toString().trim();
    final String body =
        (merged['body'] ?? merged['message'] ?? '').toString().trim();
    final String combinedText = '$title $body'.toLowerCase();

    final String eventType = (merged['type'] ??
            merged['event_type'] ??
            merged['screen'] ??
            merged['route'] ??
            merged['target'] ??
            '')
        .toString()
        .trim()
        .toLowerCase();

    final String chatId =
        (merged['chat_id'] ?? merged['chatId'] ?? merged['room_id'] ?? '')
            .toString()
            .trim();

    final String rawOrderId = (merged['order_id'] ??
            merged['orderId'] ??
            merged['related_id'] ??
            '')
        .toString()
        .trim();

    final String? orderId = rawOrderId.isNotEmpty
        ? rawOrderId
        : _extractOrderIdFromText('$title $body');

    final String explicitRole = (merged['user_role'] ??
            merged['userRole'] ??
            merged['role'] ??
            '')
        .toString()
        .trim()
        .toLowerCase();

    final bool isChat = eventType.contains('chat') ||
        eventType.contains('message') ||
        chatId.isNotEmpty ||
        title.contains('رسالة جديدة') ||
        body.contains('رسالة جديدة');

    if (isChat && ((orderId != null && orderId.isNotEmpty) || chatId.isNotEmpty)) {
      final String role = explicitRole.isNotEmpty
          ? explicitRole
          : (Supabase.instance.client.auth.currentUser != null
              ? 'customer'
              : 'customer');
      final String targetChat =
          (merged['target_chat']?.toString().trim().isNotEmpty == true)
              ? merged['target_chat'].toString().trim()
              : (role == 'courier'
                  ? 'admin_courier'
                  : 'unified_order_chat');

      _pushSafely(
        MaterialPageRoute(
          builder: (_) => ChatScreen(
            orderId:
                (orderId != null && orderId.isNotEmpty) ? orderId : chatId,
            userRole: role,
            targetChat: targetChat,
          ),
        ),
      );
      return;
    }

    final bool isPricing = eventType.contains('pricing') ||
        eventType.contains('price') ||
        eventType.contains('quote') ||
        combinedText.contains('تسعير') ||
        combinedText.contains('سعر') ||
        combinedText.contains('رسوم التوصيل');

    final bool isCourier = eventType.contains('courier') ||
        eventType.contains('delivery') ||
        explicitRole == 'courier' ||
        combinedText.contains('مندوب');

    final bool isAdmin = eventType.contains('admin') ||
        explicitRole == 'admin' ||
        combinedText.contains('مشرف') ||
        combinedText.contains('إدارة');

    final bool isTracking = eventType.contains('track') ||
        eventType.contains('on_the_way') ||
        eventType.contains('ontheway') ||
        eventType.contains('arrived') ||
        combinedText.contains('في الطريق') ||
        combinedText.contains('وصل المندوب') ||
        combinedText.contains('تتبع');

    if (isPricing) {
      if (isAdmin || explicitRole == 'admin') {
        _pushSafely(MaterialPageRoute(builder: (_) => const AdminScreen()));
        return;
      }
      if (isCourier || explicitRole == 'courier') {
        _pushSafely(MaterialPageRoute(builder: (_) => const CourierScreen()));
        return;
      }
      _pushSafely(
        MaterialPageRoute(builder: (_) => const HomeScreen(initialTabIndex: 2)),
      );
      return;
    }

    if (orderId != null && orderId.isNotEmpty) {
      if (isTracking) {
        _pushSafely(
          MaterialPageRoute(
            builder: (_) => OrderTrackingScreen(orderIdParam: orderId),
          ),
        );
        return;
      }
      if (isAdmin || explicitRole == 'admin') {
        _pushSafely(MaterialPageRoute(builder: (_) => const AdminScreen()));
        return;
      }
      if (isCourier || explicitRole == 'courier') {
        _pushSafely(MaterialPageRoute(builder: (_) => const CourierScreen()));
        return;
      }
      _pushSafely(
        MaterialPageRoute(builder: (_) => const HomeScreen(initialTabIndex: 2)),
      );
      return;
    }

    if (isAdmin || explicitRole == 'admin') {
      _pushSafely(MaterialPageRoute(builder: (_) => const AdminScreen()));
      return;
    }

    if (isCourier || explicitRole == 'courier') {
      _pushSafely(MaterialPageRoute(builder: (_) => const CourierScreen()));
      return;
    }

    if (eventType.contains('orders') ||
        eventType.contains('my_orders') ||
        combinedText.contains('طلباتي')) {
      _pushSafely(
        MaterialPageRoute(builder: (_) => const HomeScreen(initialTabIndex: 2)),
      );
      return;
    }

    _pushSafely(MaterialPageRoute(builder: (_) => const NotificationsScreen()));
  }

  static void navigateToOrderTracking(String orderId) {
    if (orderId.trim().isEmpty) return;
    _pushSafely(
      MaterialPageRoute(
        builder: (_) => OrderTrackingScreen(orderIdParam: orderId.trim()),
      ),
    );
  }

  static void _pushSafely(Route<dynamic> route) {
    final navigator = navigatorKey.currentState;
    if (navigator != null) {
      navigator.push(route);
      return;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      navigatorKey.currentState?.push(route);
    });
  }
}
