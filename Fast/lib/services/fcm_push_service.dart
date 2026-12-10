import 'dart:async';
import 'dart:convert';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const AndroidNotificationChannel kFastHighImportanceChannel =
    AndroidNotificationChannel(
  'fast_delivery_alerts_v2',
  'إشعارات Fast Delivery',
  description: 'قناة إشعارات الطلبات والمحادثات والتقييمات الفورية',
  importance: Importance.max,
  playSound: true,
  enableVibration: true,
);

class PushDispatchResult {
  final bool sent;
  final int successCount;
  final int failureCount;
  final List<String> invalidTokens;
  final String? error;

  const PushDispatchResult({
    required this.sent,
    this.successCount = 0,
    this.failureCount = 0,
    this.invalidTokens = const [],
    this.error,
  });
}

int _stableNotificationIdFromKey(String key) {
  var hash = 0x811c9dc5;
  for (final codeUnit in key.codeUnits) {
    hash ^= codeUnit;
    hash = (hash * 0x01000193) & 0x7fffffff;
  }
  return hash == 0 ? 1 : hash;
}

String _normalizeRoleName(String rawRole) {
  final r = rawRole.trim().toLowerCase();
  if (r == 'admin' ||
      r == 'supervisor' ||
      r == 'support' ||
      r == 'manager') {
    return 'admin';
  }
  if (r == 'courier' || r == 'driver' || r == 'delivery') {
    return 'courier';
  }
  if (r == 'customer' || r == 'client' || r == 'user') {
    return 'customer';
  }
  return r;
}

String _normalizePhoneDigitsBg(String phone) {
  var digitsOnly = phone.replaceAll(RegExp(r'[^0-9]'), '');
  if (digitsOnly.startsWith('00967') && digitsOnly.length > 9) {
    digitsOnly = digitsOnly.substring(5);
  }
  if (digitsOnly.startsWith('967') && digitsOnly.length > 9) {
    digitsOnly = digitsOnly.substring(3);
  }
  if (digitsOnly.startsWith('0') && digitsOnly.length > 9) {
    digitsOnly = digitsOnly.substring(1);
  }
  return digitsOnly.trim();
}

Future<bool> _shouldDisplayIncomingDataOnDevice(
  Map<String, dynamic> data,
) async {
  final targetRole = _normalizeRoleName(
    (data['recipient_role'] ??
            data['recipient_type'] ??
            data['target_role'] ??
            '')
        .toString(),
  );
  final targetId = (data['recipient_id'] ??
          data['target_id'] ??
          data['courier_id'] ??
          data['customer_id'] ??
          data['customer_phone'] ??
          '')
      .toString()
      .trim();

  try {
    final prefs = await SharedPreferences.getInstance();
    var activeRole = _normalizeRoleName(
      prefs.getString('fcm_last_role') ??
          prefs.getString('userRole') ??
          prefs.getString('user_role') ??
          '',
    );
    var activeId = (prefs.getString('fcm_last_row_id') ?? '').trim();
    var activePhone = (prefs.getString('fcm_last_phone') ??
            prefs.getString('userPhone') ??
            '')
        .trim();

    final savedCourierJson = prefs.getString('courierSessionJson') ??
        prefs.getString('saved_courier_session') ??
        '';
    final savedAdminJson = prefs.getString('adminSessionJson') ??
        prefs.getString('saved_admin_session') ??
        '';

    if (activeRole.isEmpty) {
      if (savedCourierJson.trim().isNotEmpty) {
        activeRole = 'courier';
      } else if (savedAdminJson.trim().isNotEmpty ||
          prefs.getBool('isAdmin') == true ||
          prefs.getBool('is_admin') == true) {
        activeRole = 'admin';
      } else if (activePhone.isNotEmpty) {
        activeRole = 'customer';
      } else {
        return targetId.isEmpty;
      }
    }

    if (targetRole.isNotEmpty && targetRole != activeRole) {
      return false;
    }

    if (activeRole == 'admin') {
      return true;
    }

    final targetLower = targetId.toLowerCase();
    if (targetLower == 'all' ||
        targetLower == 'couriers' ||
        targetLower == 'all_couriers' ||
        targetLower == 'broadcast') {
      return activeRole == 'courier' || targetLower == 'all' || targetLower == 'broadcast';
    }

    if (activeRole == 'customer') {
      if (targetId.isEmpty) {
        return false;
      }
      final normTarget = _normalizePhoneDigitsBg(targetId);
      final normActivePhone = _normalizePhoneDigitsBg(activePhone);
      final normActiveId = _normalizePhoneDigitsBg(activeId);

      if (normTarget.isNotEmpty) {
        if (normActivePhone.isNotEmpty && normTarget == normActivePhone) {
          return true;
        }
        if (normActiveId.isNotEmpty && normTarget == normActiveId) {
          return true;
        }
      }

      if (activeId.isNotEmpty && targetLower == activeId.toLowerCase()) {
        return true;
      }
      if (activePhone.isNotEmpty && targetLower == activePhone.toLowerCase()) {
        return true;
      }
      return false;
    }

    if (activeRole == 'courier') {
      if (targetId.isEmpty) {
        return true;
      }
      final normTarget = _normalizePhoneDigitsBg(targetId);
      final candidateIds = <String>{
        if (activeId.isNotEmpty) activeId.toLowerCase(),
        if (activePhone.isNotEmpty) activePhone.toLowerCase(),
        if ((prefs.getString('courierId') ?? '').trim().isNotEmpty)
          prefs.getString('courierId')!.trim().toLowerCase(),
        if ((prefs.getString('courier_id') ?? '').trim().isNotEmpty)
          prefs.getString('courier_id')!.trim().toLowerCase(),
        if ((prefs.getString('courierPhone') ?? '').trim().isNotEmpty)
          prefs.getString('courierPhone')!.trim().toLowerCase(),
      };
      final candidatePhones = <String>{
        if (_normalizePhoneDigitsBg(activeId).isNotEmpty)
          _normalizePhoneDigitsBg(activeId),
        if (_normalizePhoneDigitsBg(activePhone).isNotEmpty)
          _normalizePhoneDigitsBg(activePhone),
        if (_normalizePhoneDigitsBg(prefs.getString('courierPhone') ?? '')
            .isNotEmpty)
          _normalizePhoneDigitsBg(prefs.getString('courierPhone') ?? ''),
      };

      if (savedCourierJson.isNotEmpty) {
        try {
          final decoded = jsonDecode(savedCourierJson);
          if (decoded is Map) {
            for (final key in [
              'id',
              'courier_id',
              'delivery_man_id',
              'auth_user_id',
              'phone',
              'mobile',
              'name',
              'username',
            ]) {
              final val = (decoded[key] ?? '').toString().trim();
              if (val.isNotEmpty) {
                candidateIds.add(val.toLowerCase());
                final norm = _normalizePhoneDigitsBg(val);
                if (norm.isNotEmpty) {
                  candidatePhones.add(norm);
                }
              }
            }
          }
        } catch (_) {}
      }

      if (candidateIds.contains(targetLower)) {
        return true;
      }
      if (normTarget.isNotEmpty && candidatePhones.contains(normTarget)) {
        return true;
      }
      return false;
    }
  } catch (_) {}

  return false;
}

final Map<String, DateTime> _bgRecentMessageTimestamps = <String, DateTime>{};

bool _isDuplicateBackgroundMessage(RemoteMessage message, String contentKey) {
  final now = DateTime.now();
  _bgRecentMessageTimestamps.removeWhere(
    (_, ts) => now.difference(ts).inSeconds > 60,
  );
  final candidates = <String>[
    if (contentKey.replaceAll('|', '').isNotEmpty) 'bg_content|$contentKey',
    if ((message.messageId ?? '').trim().isNotEmpty)
      'bg_id|${message.messageId!.trim()}',
  ];
  for (final k in candidates) {
    if (_bgRecentMessageTimestamps.containsKey(k)) {
      return true;
    }
  }
  for (final k in candidates) {
    _bgRecentMessageTimestamps[k] = now;
  }
  return false;
}

@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  try {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp().timeout(const Duration(seconds: 15));
    }
  } catch (e) {
    debugPrint('FCM Background init error: $e');
  }

  try {
    if (message.data.isNotEmpty) {
      final allowed = await _shouldDisplayIncomingDataOnDevice(message.data);
      if (!allowed) {
        debugPrint(
            'FCM Background filtered out notification for non-active role/user');
        return;
      }
    }

    final title = (message.notification?.title ?? message.data['title'] ?? '')
        .toString()
        .trim();
    final body = (message.notification?.body ??
            message.data['body'] ??
            message.data['message'] ??
            '')
        .toString()
        .trim();
    final orderId = (message.data['order_id'] ?? message.data['chat_id'] ?? '')
        .toString()
        .trim();
    final eventType = (message.data['event_type'] ?? message.data['type'] ?? '')
        .toString()
        .trim()
        .toLowerCase();

    final contentKey =
        (eventType.contains('chat') || eventType.contains('message'))
            ? 'chat|$orderId|$title|$body'
            : 'notif|$orderId|$eventType|$title|$body';

    if (_isDuplicateBackgroundMessage(message, contentKey)) {
      return;
    }

    if (message.notification == null &&
        message.data.isNotEmpty &&
        (title.isNotEmpty || body.isNotEmpty)) {
      final plugin = FlutterLocalNotificationsPlugin();
      const androidInit =
          AndroidInitializationSettings('@drawable/ic_stat_notification');
      await plugin.initialize(
        const InitializationSettings(android: androidInit),
      );
      final androidPlugin = plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
      await androidPlugin
          ?.createNotificationChannel(kFastHighImportanceChannel);

      final dedupeKey = 'bg|$contentKey';
      final notifId = _stableNotificationIdFromKey(dedupeKey);

      await plugin.show(
        notifId,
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
            tag: dedupeKey,
          ),
        ),
        payload: jsonEncode(message.data),
      );
    }
  } catch (e) {
    debugPrint('FCM Background local notification display error: $e');
  }

  debugPrint('FCM Background message handled: ${message.messageId}');
}

class FcmPushService {
  static final FlutterLocalNotificationsPlugin localNotificationsPlugin =
      FlutterLocalNotificationsPlugin();

  static const AndroidNotificationChannel highImportanceChannel =
      kFastHighImportanceChannel;

  static String? _lastRole;
  static dynamic _lastRowId;
  static String? _lastPhone;
  static String? _cachedToken;
  static bool _firebaseReady = false;
  static bool _localPluginInitialized = false;
  static bool _listenersInitialized = false;
  static bool _openedListenersAttached = false;
  static bool _refreshListenerAttached = false;
  static Future<void>? _initFuture;
  static Future<String?>? _tokenInFlightFuture;
  static Timer? _pendingSyncTimer;
  static int _pendingSyncAttempt = 0;
  static void Function(Map<String, dynamic> payload)? _onTapCallback;
  static void Function(Map<String, dynamic> messageData)? _onForegroundMessage;
  static void Function(String rawPayload)? _onLocalPayloadTap;
  static final Map<String, DateTime> _recentMessageTimestamps =
      <String, DateTime>{};
  static final Set<String> _handledOpenedMessageKeys = <String>{};

  static void setForegroundMessageHandler(
    void Function(Map<String, dynamic> messageData)? handler,
  ) {
    _onForegroundMessage = handler;
  }

  static String? get cachedToken => _cachedToken;

  static Future<bool> hasNotificationPermission() async {
    try {
      await _ensureFirebaseInitialized();
      final settings =
          await FirebaseMessaging.instance.getNotificationSettings();
      final fcmGranted =
          settings.authorizationStatus == AuthorizationStatus.authorized ||
              settings.authorizationStatus == AuthorizationStatus.provisional;

      final androidPlugin = localNotificationsPlugin
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      if (androidPlugin != null) {
        final androidEnabled = await androidPlugin.areNotificationsEnabled();
        if (androidEnabled == false) {
          return false;
        }
      }
      return fcmGranted;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> openAppNotificationSettings() async {
    try {
      final androidPlugin = localNotificationsPlugin
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      if (androidPlugin != null) {
        final granted = await androidPlugin.requestNotificationsPermission();
        return granted ?? false;
      }
    } catch (_) {}
    return false;
  }

  static String _buildMessageDedupeKey(RemoteMessage message) {
    final title = (message.notification?.title ?? message.data['title'] ?? '')
        .toString()
        .trim();
    final body = (message.notification?.body ??
            message.data['body'] ??
            message.data['message'] ??
            '')
        .toString()
        .trim();
    final orderId = (message.data['order_id'] ?? message.data['chat_id'] ?? '')
        .toString()
        .trim();
    final eventType = (message.data['event_type'] ?? message.data['type'] ?? '')
        .toString()
        .trim()
        .toLowerCase();

    if (eventType.contains('chat') || eventType.contains('message')) {
      return 'chat|$orderId|$title|$body';
    }
    return 'notif|$orderId|$eventType|$title|$body';
  }

  static bool isDuplicateKey(String key) {
    final clean = key.trim();
    if (clean.isEmpty) return false;
    final now = DateTime.now();
    _recentMessageTimestamps.removeWhere(
      (_, ts) => now.difference(ts).inSeconds > 60,
    );
    if (_recentMessageTimestamps.containsKey(clean)) {
      return true;
    }
    _recentMessageTimestamps[clean] = now;
    return false;
  }

  static bool _isDuplicateIncomingMessage(RemoteMessage message) {
    final contentKey = _buildMessageDedupeKey(message);
    if (contentKey.replaceAll('|', '').isNotEmpty &&
        isDuplicateKey(contentKey)) {
      return true;
    }

    final msgId = (message.messageId ?? '').trim();
    if (msgId.isNotEmpty) {
      final idKey = 'id|$msgId';
      if (isDuplicateKey(idKey)) {
        return true;
      }
    }
    return false;
  }

  static Future<void> _ensureFirebaseInitialized() async {
    if (_firebaseReady && Firebase.apps.isNotEmpty) return;
    if (_initFuture != null) {
      await _initFuture;
      return;
    }
    _initFuture = () async {
      try {
        if (Firebase.apps.isEmpty) {
          await Firebase.initializeApp().timeout(const Duration(seconds: 16));
        }
        _firebaseReady = Firebase.apps.isNotEmpty;
      } catch (e) {
        if (Firebase.apps.isNotEmpty) {
          _firebaseReady = true;
        }
        debugPrint('FCM Firebase.initializeApp error: $e');
      } finally {
        _initFuture = null;
      }
    }();
    await _initFuture;
  }

  static Future<void> ensureLocalNotificationsInitialized({
    void Function(String rawPayload)? onLocalPayloadTap,
  }) async {
    if (onLocalPayloadTap != null) {
      _onLocalPayloadTap = onLocalPayloadTap;
    }
    if (_localPluginInitialized) return;

    try {
      const androidInit =
          AndroidInitializationSettings('@drawable/ic_stat_notification');
      const iosInit = DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      );
      const initSettings = InitializationSettings(
        android: androidInit,
        iOS: iosInit,
      );

      await localNotificationsPlugin.initialize(
        initSettings,
        onDidReceiveNotificationResponse: (NotificationResponse response) {
          final raw = response.payload;
          if (raw == null || raw.isEmpty) return;

          if (_onTapCallback != null) {
            try {
              final decoded = jsonDecode(raw);
              if (decoded is Map) {
                _onTapCallback!(Map<String, dynamic>.from(decoded));
                return;
              }
            } catch (_) {}
            _onTapCallback!({'order_id': raw, 'raw_payload': raw});
            return;
          }

          if (_onLocalPayloadTap != null) {
            _onLocalPayloadTap!(raw);
          }
        },
      );

      final androidPlugin = localNotificationsPlugin
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      await androidPlugin?.createNotificationChannel(highImportanceChannel);
      _localPluginInitialized = true;
    } catch (e) {
      debugPrint('FCM local notifications init error: $e');
    }
  }

  static Future<void> initialize({
    void Function(Map<String, dynamic> payload)? onNotificationTap,
    void Function(Map<String, dynamic> messageData)? onForegroundMessage,
  }) async {
    if (onNotificationTap != null) {
      _onTapCallback = onNotificationTap;
    }
    if (onForegroundMessage != null) {
      _onForegroundMessage = onForegroundMessage;
    }

    await _ensureFirebaseInitialized();
    await ensureLocalNotificationsInitialized();

    if (!_listenersInitialized) {
      _listenersInitialized = true;

      try {
        FirebaseMessaging.onBackgroundMessage(
          firebaseMessagingBackgroundHandler,
        );
      } catch (e) {
        debugPrint('FCM onBackgroundMessage error: $e');
      }

      try {
        await FirebaseMessaging.instance
            .setForegroundNotificationPresentationOptions(
          alert: false,
          badge: true,
          sound: false,
        );
      } catch (e) {
        debugPrint('FCM foreground options error: $e');
      }

      FirebaseMessaging.onMessage.listen((RemoteMessage message) async {
        final dedupeKey = _buildMessageDedupeKey(message);
        if (_isDuplicateIncomingMessage(message)) return;

        if (dedupeKey.replaceAll('|', '').isNotEmpty) {
          isDuplicateKey(dedupeKey);
        }

        final combined = <String, dynamic>{
          ...message.data,
          if (message.notification?.title != null)
            'title': message.notification!.title,
          if (message.notification?.body != null)
            'body': message.notification!.body,
          if (message.messageId != null) 'message_id': message.messageId,
        };

        final allowed = await _shouldDisplayIncomingDataOnDevice(combined);
        if (!allowed) {
          return;
        }

        final title = (combined['title'] ?? '').toString().trim();
        final body = (combined['body'] ?? combined['message'] ?? '')
            .toString()
            .trim();

        if (_onForegroundMessage != null) {
          try {
            _onForegroundMessage!(combined);
          } catch (e) {
            debugPrint('FCM onForegroundMessage callback error: $e');
          }
        }

        if (title.isNotEmpty || body.isNotEmpty) {
          try {
            final notifId = _stableNotificationIdFromKey(dedupeKey);
            await localNotificationsPlugin.show(
              notifId,
              title.isNotEmpty ? title : 'إشعار جديد 🔔',
              body,
              NotificationDetails(
                android: AndroidNotificationDetails(
                  highImportanceChannel.id,
                  highImportanceChannel.name,
                  channelDescription: highImportanceChannel.description,
                  icon: '@drawable/ic_stat_notification',
                  importance: Importance.max,
                  priority: Priority.high,
                  playSound: true,
                  enableVibration: true,
                  tag: dedupeKey,
                ),
              ),
              payload: jsonEncode(combined),
            );
          } catch (e) {
            debugPrint('FCM foreground show error: $e');
          }
        }
      });

      messagingTokenRefreshListener();
    }

    if (!_openedListenersAttached && _onTapCallback != null) {
      _openedListenersAttached = true;
      FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage message) {
        final key =
            (message.messageId ?? _buildMessageDedupeKey(message)).trim();
        if (key.isNotEmpty && _handledOpenedMessageKeys.contains(key)) return;
        if (key.isNotEmpty) _handledOpenedMessageKeys.add(key);

        final combined = <String, dynamic>{
          ...message.data,
          if (message.notification?.title != null)
            'title': message.notification!.title,
          if (message.notification?.body != null)
            'body': message.notification!.body,
        };
        _onTapCallback?.call(combined);
      });

      try {
        final initialMsg = await FirebaseMessaging.instance.getInitialMessage();
        if (initialMsg != null) {
          final key =
              (initialMsg.messageId ?? _buildMessageDedupeKey(initialMsg))
                  .trim();
          if (key.isNotEmpty && !_handledOpenedMessageKeys.contains(key)) {
            _handledOpenedMessageKeys.add(key);
            final combined = <String, dynamic>{
              ...initialMsg.data,
              if (initialMsg.notification?.title != null)
                'title': initialMsg.notification!.title,
              if (initialMsg.notification?.body != null)
                'body': initialMsg.notification!.body,
            };
            _onTapCallback?.call(combined);
          }
        }
      } catch (e) {
        debugPrint('FCM getInitialMessage error: $e');
      }
    }
  }

  static void messagingTokenRefreshListener() {
    if (_refreshListenerAttached) return;
    _refreshListenerAttached = true;
    FirebaseMessaging.instance.onTokenRefresh.listen((newToken) async {
      final clean = newToken.trim();
      if (clean.isEmpty) return;
      _cachedToken = clean;
      debugPrint('FCM Token refreshed: $clean');

      String? role = _lastRole;
      dynamic rowId = _lastRowId;
      String? phone = _lastPhone;

      if (role == null || (rowId == null && phone == null)) {
        try {
          final prefs = await SharedPreferences.getInstance();
          role ??= prefs.getString('fcm_last_role');
          rowId ??= prefs.getString('fcm_last_row_id');
          phone ??= prefs.getString('fcm_last_phone') ??
              prefs.getString('userPhone');
          if (role == null) {
            if ((prefs.getString('courierSessionJson') ??
                    prefs.getString('saved_courier_session') ??
                    '')
                .trim()
                .isNotEmpty) {
              role = 'courier';
            } else if ((prefs.getString('adminSessionJson') ??
                    prefs.getString('saved_admin_session') ??
                    '')
                .trim()
                .isNotEmpty) {
              role = 'admin';
            } else if (phone != null && phone.trim().isNotEmpty) {
              role = 'customer';
            }
          }
        } catch (_) {}
      }

      if (role != null || rowId != null || phone != null) {
        unawaited(
          syncTokenForCurrentUser(
            role: role,
            rowId: rowId,
            phone: phone,
            explicitToken: clean,
          ),
        );
      }
    });
  }

  static Future<NotificationSettings?> requestPermissionSafe() async {
    try {
      await _ensureFirebaseInitialized();
      final settings = await FirebaseMessaging.instance
          .requestPermission(
            alert: true,
            badge: true,
            sound: true,
          )
          .timeout(const Duration(seconds: 15));
      try {
        final androidPlugin = localNotificationsPlugin
            .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin>();
        await androidPlugin?.requestNotificationsPermission();
      } catch (_) {}
      debugPrint('FCM permission status: ${settings.authorizationStatus}');
      return settings;
    } catch (e) {
      debugPrint('FCM requestPermission error: $e');
      return null;
    }
  }

  static Future<void> requestPermissionAndSyncToken({
    String? role,
    dynamic rowId,
    String? phone,
  }) async {
    await requestPermissionSafe();
    await syncTokenForCurrentUser(
      role: role,
      rowId: rowId,
      phone: phone,
    );
  }

  static Future<String?> getToken({int retries = 5}) =>
      getTokenSafe(retries: retries);

  static Future<String?> getTokenSafe({int retries = 5}) async {
    if (_cachedToken != null && _cachedToken!.trim().isNotEmpty) {
      return _cachedToken;
    }
    if (_tokenInFlightFuture != null) {
      return await _tokenInFlightFuture;
    }

    _tokenInFlightFuture = () async {
      await _ensureFirebaseInitialized();
      await requestPermissionSafe();

      for (int attempt = 1; attempt <= retries; attempt++) {
        try {
          final timeoutSeconds = 15 + (attempt * 4);
          final token = await FirebaseMessaging.instance
              .getToken()
              .timeout(Duration(seconds: timeoutSeconds));
          if (token != null && token.trim().isNotEmpty) {
            _cachedToken = token.trim();
            debugPrint('FCM Token obtained (attempt $attempt): $_cachedToken');
            return _cachedToken;
          }
          debugPrint('FCM getToken returned null/empty on attempt $attempt');
        } catch (e) {
          debugPrint('FCM getToken attempt $attempt failed: $e');
        }
        if (attempt < retries) {
          await Future.delayed(Duration(seconds: attempt * 2));
        }
      }

      if (_cachedToken == null || _cachedToken!.isEmpty) {
        debugPrint('FCM final token is still null/empty after $retries attempts');
      }
      return _cachedToken;
    }();

    try {
      return await _tokenInFlightFuture;
    } finally {
      _tokenInFlightFuture = null;
    }
  }

  static String _normalizePhoneDigits(String phone) =>
      _normalizePhoneDigitsBg(phone);

  static Future<void> _persistTargetMeta({
    String? role,
    dynamic rowId,
    String? phone,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final cleanRole = _normalizeRoleName(role ?? '');
      if (cleanRole.isNotEmpty) {
        await prefs.setString('fcm_last_role', cleanRole);
      }
      if (rowId != null && rowId.toString().trim().isNotEmpty) {
        await prefs.setString('fcm_last_row_id', rowId.toString().trim());
      } else if (cleanRole == 'customer' &&
          phone != null &&
          phone.trim().isNotEmpty) {
        await prefs.setString(
            'fcm_last_row_id', _normalizePhoneDigits(phone.trim()));
      }
      if (phone != null && phone.trim().isNotEmpty) {
        await prefs.setString(
            'fcm_last_phone', _normalizePhoneDigits(phone.trim()));
      }
    } catch (_) {}
  }

  static Future<void> _hydrateTargetMetaFromPrefsIfMissing() async {
    if (_lastRole != null &&
        (_lastRowId != null || _lastPhone != null || _lastRole == 'admin')) {
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedRole = _normalizeRoleName(prefs.getString('fcm_last_role') ?? '');
      final savedId = (prefs.getString('fcm_last_row_id') ?? '').trim();
      final savedPhone = (prefs.getString('fcm_last_phone') ?? '').trim();
      if (savedRole.isNotEmpty) {
        _lastRole = savedRole;
      }
      if (savedId.isNotEmpty) {
        _lastRowId = savedId;
      }
      if (savedPhone.isNotEmpty) {
        _lastPhone = savedPhone;
      }
    } catch (_) {}
  }

  static void _scheduleRetryTokenSync() {
    if (_pendingSyncTimer?.isActive == true) return;
    if (_pendingSyncAttempt >= 6) return;

    const delaysInSeconds = [6, 15, 30, 45, 60, 90];
    final delaySec = delaysInSeconds[_pendingSyncAttempt.clamp(0, 5)];
    _pendingSyncAttempt++;

    _pendingSyncTimer = Timer(Duration(seconds: delaySec), () async {
      final ok = await syncTokenForCurrentUser(isRetry: true);
      if (ok) {
        _pendingSyncAttempt = 0;
        _pendingSyncTimer?.cancel();
        _pendingSyncTimer = null;
      }
    });
  }

  static Future<void> retryPendingTokenSyncIfNeeded() async {
    await _hydrateTargetMetaFromPrefsIfMissing();
    if (_lastRole != null &&
        (_lastRowId != null || _lastPhone != null || _lastRole == 'admin')) {
      final ok = await syncTokenForCurrentUser(isRetry: true);
      if (ok) {
        _pendingSyncAttempt = 0;
        _pendingSyncTimer?.cancel();
        _pendingSyncTimer = null;
      }
    }
  }

  static Future<void> _detachTokenFromOtherRoles(
    String token, {
    required String activeRole,
  }) async {
    if (token.trim().isEmpty) return;
    final supabase = Supabase.instance.client;
    for (final otherTable in ['customers', 'admins', 'couriers']) {
      if (activeRole == 'customer' && otherTable == 'customers') continue;
      if (activeRole == 'admin' && otherTable == 'admins') continue;
      if (activeRole == 'courier' && otherTable == 'couriers') continue;
      try {
        await supabase
            .from(otherTable)
            .update({'fcm_token': null})
            .eq('fcm_token', token.trim())
            .timeout(const Duration(seconds: 15));
      } catch (_) {}
    }
  }

  static Future<void> cleanupInvalidTokens(
    List<String> invalidTokens, {
    String? role,
  }) async {
    final cleanTokens = invalidTokens
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList();
    if (cleanTokens.isEmpty) return;

    final supabase = Supabase.instance.client;
    final targetTables = role != null && role.trim().isNotEmpty
        ? switch (_normalizeRoleName(role)) {
            'courier' => ['couriers'],
            'admin' => ['admins'],
            'customer' => ['customers'],
            _ => ['customers', 'couriers', 'admins'],
          }
        : ['customers', 'couriers', 'admins'];

    for (final table in targetTables) {
      for (final tok in cleanTokens) {
        try {
          await supabase
              .from(table)
              .update({'fcm_token': null})
              .eq('fcm_token', tok)
              .timeout(const Duration(seconds: 12));
        } catch (_) {}
      }
    }
  }

  static Future<bool> syncTokenForCurrentUser({
    String? role,
    dynamic rowId,
    String? phone,
    String? explicitToken,
    bool isRetry = false,
  }) async {
    if (!isRetry) {
      _pendingSyncAttempt = 0;
      _pendingSyncTimer?.cancel();
      _pendingSyncTimer = null;
    }

    await _hydrateTargetMetaFromPrefsIfMissing();

    if (role != null && role.trim().isNotEmpty) {
      final nextRole = _normalizeRoleName(role);
      if (_lastRole != null && _lastRole != nextRole) {
        _lastRowId = null;
        _lastPhone = null;
      }
      _lastRole = nextRole;
    }
    if (rowId != null && rowId.toString().trim().isNotEmpty) {
      _lastRowId = rowId;
    }
    if (phone != null && phone.trim().isNotEmpty) {
      _lastPhone = phone.trim();
    }

    await _persistTargetMeta(
      role: _lastRole,
      rowId: _lastRowId,
      phone: _lastPhone,
    );

    final effectiveRole = _lastRole;
    final effectiveId = _lastRowId;
    final effectivePhone = _lastPhone;

    final token = (explicitToken?.trim().isNotEmpty == true)
        ? explicitToken!.trim()
        : await getTokenSafe();

    if (token == null || token.isEmpty) {
      debugPrint('FCM syncTokenForCurrentUser postponed: token is null/empty');
      _scheduleRetryTokenSync();
      return false;
    }

    final hasValidId =
        effectiveId != null && effectiveId.toString().trim().isNotEmpty;
    final hasValidPhone =
        effectivePhone != null && effectivePhone.trim().isNotEmpty;

    if (effectiveRole == null ||
        (effectiveRole != 'admin' && !hasValidId && !hasValidPhone)) {
      debugPrint(
        'FCM syncTokenForCurrentUser aborted: missing role/id/phone (role=$effectiveRole, id=$effectiveId, phone=$effectivePhone)',
      );
      return false;
    }

    final supabase = Supabase.instance.client;
    try {
      String table;
      if (effectiveRole == 'courier') {
        table = 'couriers';
      } else if (effectiveRole == 'admin') {
        table = 'admins';
      } else if (effectiveRole == 'customer') {
        table = 'customers';
      } else {
        debugPrint('FCM syncTokenForCurrentUser unknown role: $effectiveRole');
        return false;
      }

      try {
        await supabase
            .from(table)
            .update({'fcm_token': null})
            .eq('fcm_token', token)
            .timeout(const Duration(seconds: 15));
      } catch (_) {}
      await _detachTokenFromOtherRoles(token, activeRole: effectiveRole);

      if (hasValidId) {
        final idVal = effectiveId.toString().trim();
        final parsedIntId = int.tryParse(idVal);
        final filterId = parsedIntId ?? idVal;
        try {
          final updatedById = await supabase
              .from(table)
              .update({'fcm_token': token})
              .eq('id', filterId)
              .select('id')
              .timeout(const Duration(seconds: 18));
          if (updatedById.isNotEmpty) {
            final resolvedId = updatedById.first['id'] ?? filterId;
            _lastRowId = resolvedId;
            await _persistTargetMeta(
              role: effectiveRole,
              rowId: resolvedId,
              phone: effectivePhone,
            );
            debugPrint('FCM synced to $table by id=$resolvedId');
            return true;
          }
        } catch (e) {
          debugPrint('FCM update with select fallback ($table by id): $e');
          await supabase
              .from(table)
              .update({'fcm_token': token})
              .eq('id', filterId)
              .timeout(const Duration(seconds: 18));
          await _persistTargetMeta(
            role: effectiveRole,
            rowId: filterId,
            phone: effectivePhone,
          );
          return true;
        }
      }

      if (hasValidPhone) {
        final rawPhone = effectivePhone!.trim();
        final norm = _normalizePhoneDigits(rawPhone);
        final candidates = <String>{
          rawPhone,
          if (norm.isNotEmpty) norm,
          if (norm.isNotEmpty) '+967$norm',
          if (norm.isNotEmpty) '967$norm',
          if (norm.isNotEmpty) '0$norm',
        }.where((s) => s.isNotEmpty).toList();

        if (candidates.isNotEmpty) {
          final orFilter = candidates.map((c) => 'phone.eq.$c').join(',');
          try {
            final updatedByPhone = await supabase
                .from(table)
                .update({'fcm_token': token})
                .or(orFilter)
                .select('id')
                .timeout(const Duration(seconds: 18));
            if (updatedByPhone.isNotEmpty) {
              final resolvedId = updatedByPhone.first['id'];
              if (resolvedId != null) {
                _lastRowId = resolvedId;
                await _persistTargetMeta(
                  role: effectiveRole,
                  rowId: resolvedId,
                  phone: effectivePhone,
                );
              }
              debugPrint(
                  'FCM synced to $table by phone candidates=$candidates');
              return true;
            }
          } catch (e) {
            debugPrint(
                'FCM update with select fallback ($table by phone): $e');
            await supabase
                .from(table)
                .update({'fcm_token': token})
                .or(orFilter)
                .timeout(const Duration(seconds: 18));
            return true;
          }
        }
      }

      if (effectiveRole == 'admin') {
        final admins = await supabase
            .from('admins')
            .select('id')
            .limit(1)
            .timeout(const Duration(seconds: 18));
        if (admins.isNotEmpty && admins.first['id'] != null) {
          final adminId = admins.first['id'];
          await supabase
              .from('admins')
              .update({'fcm_token': token})
              .eq('id', adminId)
              .timeout(const Duration(seconds: 18));
          _lastRowId = adminId;
          await _persistTargetMeta(
            role: 'admin',
            rowId: adminId,
            phone: effectivePhone,
          );
          debugPrint('FCM synced to admins fallback id=$adminId');
          return true;
        }
      }

      _scheduleRetryTokenSync();
      return false;
    } catch (e) {
      debugPrint('Error syncing FCM token to Supabase ($effectiveRole): $e');
      _scheduleRetryTokenSync();
      return false;
    }
  }

  static Future<void> clearTokenForCurrentUser({
    String? role,
    dynamic rowId,
    String? phone,
  }) async {
    _pendingSyncTimer?.cancel();
    _pendingSyncTimer = null;
    _pendingSyncAttempt = 0;
    _lastRole = null;
    _lastRowId = null;
    _lastPhone = null;

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('fcm_last_role');
      await prefs.remove('fcm_last_row_id');
      await prefs.remove('fcm_last_phone');
    } catch (_) {}

    try {
      final cleanRole = _normalizeRoleName(role ?? '');
      if (cleanRole.isEmpty) return;

      final supabase = Supabase.instance.client;
      final String table;
      if (cleanRole == 'courier') {
        table = 'couriers';
      } else if (cleanRole == 'admin') {
        table = 'admins';
      } else if (cleanRole == 'customer') {
        table = 'customers';
      } else {
        return;
      }

      if (rowId != null && rowId.toString().trim().isNotEmpty) {
        final rawId = rowId.toString().trim();
        final filterId = int.tryParse(rawId) ?? rawId;
        await supabase
            .from(table)
            .update({'fcm_token': null})
            .eq('id', filterId)
            .timeout(const Duration(seconds: 15));
        return;
      }

      if (phone != null && phone.trim().isNotEmpty) {
        final norm = _normalizePhoneDigits(phone.trim());
        final candidates = <String>{
          phone.trim(),
          if (norm.isNotEmpty) norm,
          if (norm.isNotEmpty) '+967$norm',
          if (norm.isNotEmpty) '967$norm',
          if (norm.isNotEmpty) '0$norm',
        }.where((s) => s.isNotEmpty).toList();
        if (candidates.isNotEmpty) {
          final orFilter = candidates.map((c) => 'phone.eq.$c').join(',');
          await supabase
              .from(table)
              .update({'fcm_token': null})
              .or(orFilter)
              .timeout(const Duration(seconds: 15));
        }
      }
    } catch (e) {
      debugPrint('Error clearing FCM token: $e');
    }
  }

  static Future<PushDispatchResult> sendPushToTokensDetailed({
    required List<String> tokens,
    required String title,
    required String body,
    Map<String, dynamic>? data,
    String? eventType,
  }) async {
    final cleanTokens = tokens
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList();
    if (cleanTokens.isEmpty) {
      return const PushDispatchResult(
        sent: false,
        error: 'no_tokens',
      );
    }

    final cleanEventType = (eventType ?? '').trim();
    final payloadData = <String, dynamic>{
      if (data != null) ...data,
      if (cleanEventType.isNotEmpty) 'event_type': cleanEventType,
      if (cleanEventType.isNotEmpty && (data == null || data['type'] == null))
        'type': cleanEventType,
    };

    String? lastError;
    for (int attempt = 1; attempt <= 3; attempt++) {
      try {
        final response = await Supabase.instance.client.functions
            .invoke(
              'send-fcm-push',
              body: {
                'tokens': cleanTokens,
                'title': title.trim(),
                'body': body.trim(),
                if (cleanEventType.isNotEmpty) 'event_type': cleanEventType,
                'data': payloadData,
              },
            )
            .timeout(const Duration(seconds: 25));

        debugPrint(
          'FCM send-fcm-push response (attempt $attempt, status ${response.status}): ${response.data}',
        );

        if (response.status >= 200 && response.status < 300) {
          var successCount = cleanTokens.length;
          var failureCount = 0;
          final invalidTokens = <String>[];

          final respData = response.data;
          if (respData is Map) {
            if (respData['successCount'] is num) {
              successCount = (respData['successCount'] as num).toInt();
            } else if (respData['success_count'] is num) {
              successCount = (respData['success_count'] as num).toInt();
            }
            if (respData['failureCount'] is num) {
              failureCount = (respData['failureCount'] as num).toInt();
            } else if (respData['failure_count'] is num) {
              failureCount = (respData['failure_count'] as num).toInt();
            }
            for (final listKey in [
              'invalidTokens',
              'invalid_tokens',
              'failedTokens',
              'failed_tokens',
            ]) {
              final rawList = respData[listKey];
              if (rawList is List) {
                for (final item in rawList) {
                  final tok = item?.toString().trim() ?? '';
                  if (tok.isNotEmpty) invalidTokens.add(tok);
                }
              }
            }
          }

          if (invalidTokens.isNotEmpty) {
            unawaited(cleanupInvalidTokens(invalidTokens));
          }

          return PushDispatchResult(
            sent: successCount > 0,
            successCount: successCount,
            failureCount: failureCount,
            invalidTokens: invalidTokens,
          );
        } else {
          lastError = 'http_${response.status}';
        }
      } catch (e) {
        lastError = e.toString();
        debugPrint('FCM send-fcm-push error (attempt $attempt): $e');
      }
      if (attempt < 3) {
        await Future.delayed(Duration(seconds: attempt * 2));
      }
    }

    return PushDispatchResult(
      sent: false,
      failureCount: cleanTokens.length,
      error: lastError ?? 'unknown_error',
    );
  }

  static Future<bool> sendPushToTokens({
    required List<String> tokens,
    required String title,
    required String body,
    Map<String, dynamic>? data,
    String? eventType,
  }) async {
    final res = await sendPushToTokensDetailed(
      tokens: tokens,
      title: title,
      body: body,
      data: data,
      eventType: eventType,
    );
    return res.sent;
  }

  static Future<bool> sendRatingNotificationToCourier({
    required List<String> courierTokens,
    required String courierName,
    required double rating,
    String? comment,
    dynamic orderId,
    dynamic courierId,
  }) async {
    final starsText = rating.toStringAsFixed(1);
    final cleanComment = (comment ?? '').trim();
    final bodyText = cleanComment.isNotEmpty
        ? 'قيّم العميل تجربته معك بـ $starsText ⭐: "$cleanComment"'
        : 'قيّم العميل تجربته معك بـ $starsText ⭐';

    return sendPushToTokens(
      tokens: courierTokens,
      title: 'تقييم جديد ⭐',
      body: bodyText,
      eventType: 'courier_rating',
      data: {
        'type': 'courier_rating',
        'recipient_role': 'courier',
        'target_role': 'courier',
        if (courierId != null && courierId.toString().trim().isNotEmpty)
          'recipient_id': courierId.toString().trim(),
        if (courierId != null && courierId.toString().trim().isNotEmpty)
          'courier_id': courierId.toString().trim(),
        'courier_name': courierName,
        'rating': starsText,
        if (cleanComment.isNotEmpty) 'comment': cleanComment,
        if (orderId != null && orderId.toString().trim().isNotEmpty)
          'order_id': orderId.toString().trim(),
      },
    );
  }
}
