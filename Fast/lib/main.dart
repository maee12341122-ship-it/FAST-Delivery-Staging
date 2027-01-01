import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'services/fcm_push_service.dart';
import 'services/notification_service.dart';
import 'providers/app_state.dart';
import 'screens/splash_screen.dart';
import 'screens/onboarding_screen.dart';
import 'screens/home_screen.dart';
import 'screens/order_tracking_screen.dart';
import 'screens/chat_screen.dart';
import 'screens/courier_screen.dart';
import 'screens/admin_screen.dart';
import 'screens/admin_login_screen.dart';
import 'widgets/app_maintenance_gate.dart';
import 'screens/notifications_screen.dart';

final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

const String _kSupabaseUrl = 'https://pzokmpthkpuofrntufyp.supabase.co';
const String _kSupabaseAnonKey =
    'sb_publishable_uI01Ippgs8yXi9k18JO8DQ_Zm74RqQf';

bool _supabaseInitialized = false;

Future<void> _ensureSupabaseInitialized({int maxAttempts = 3}) async {
  if (_supabaseInitialized) return;
  for (int attempt = 1; attempt <= maxAttempts; attempt++) {
    try {
      await Supabase.initialize(
        url: _kSupabaseUrl,
        anonKey: _kSupabaseAnonKey,
        realtimeClientOptions: const RealtimeClientOptions(
          timeout: Duration(seconds: 30),
        ),
      ).timeout(const Duration(seconds: 20));
      _supabaseInitialized = true;
      return;
    } catch (e) {
      final msg = e.toString().toLowerCase();
      if (msg.contains('already been initialized') ||
          msg.contains('already initialized')) {
        _supabaseInitialized = true;
        return;
      }
      debugPrint('⚠️ محاولة تهيئة Supabase ($attempt/$maxAttempts) فشلت: $e');
      if (attempt < maxAttempts) {
        await Future.delayed(Duration(seconds: attempt * 2));
      }
    }
  }
}

void _keepRealtimeAndTokensAlive(AppState appState) {
  unawaited(() async {
    try {
      if (!_supabaseInitialized) {
        await _ensureSupabaseInitialized(maxAttempts: 2);
      }
      if (_supabaseInitialized) {
        final realtime = Supabase.instance.client.realtime;
        if (!realtime.isConnected) {
          realtime.connect();
        }
      }
    } catch (e) {
      debugPrint('⚠️ تعذر إعادة تنشيط اتصال Realtime: $e');
    }

    try {
      await FcmPushService.retryPendingTokenSyncIfNeeded();
      await appState.syncFcmTokenForCurrentUsers();
    } catch (e) {
      debugPrint('⚠️ تعذر تحديث مزامنة التوكن: $e');
    }
  }());
}

String _normalizeAppRole(String raw) {
  final r = raw.trim().toLowerCase();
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

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final prefs = await SharedPreferences.getInstance();
  final bool hasSeenOnboarding = prefs.getBool('has_seen_onboarding') ?? false;

  await _ensureSupabaseInitialized();

  final appState = AppState();

  void pushRouteSafely(Route<dynamic> route) {
    final nav = navigatorKey.currentState;
    if (nav != null) {
      nav.push(route);
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      navigatorKey.currentState?.push(route);
    });
  }

  String resolveStoredOrActiveRole(Map<String, dynamic> data) {
    final explicitRole = _normalizeAppRole(
      (data['recipient_role'] ??
              data['target_role'] ??
              data['user_role'] ??
              data['userRole'] ??
              data['role'] ??
              '')
          .toString(),
    );
    if (explicitRole.isNotEmpty) return explicitRole;

    if (appState.isAdminLoggedIn) return 'admin';
    if (appState.currentCourier != null) return 'courier';

    final savedRole = _normalizeAppRole(
      prefs.getString('fcm_last_role') ??
          prefs.getString('userRole') ??
          prefs.getString('user_role') ??
          '',
    );
    if (savedRole.isNotEmpty) return savedRole;

    if (prefs.getBool('isAdmin') == true ||
        prefs.getBool('is_admin') == true ||
        (prefs.getString('adminSessionJson') ??
                prefs.getString('saved_admin_session') ??
                '')
            .trim()
            .isNotEmpty) {
      return 'admin';
    }

    if ((prefs.getString('courierSessionJson') ??
                prefs.getString('saved_courier_session') ??
                prefs.getString('courierId') ??
                '')
            .trim()
            .isNotEmpty) {
      return 'courier';
    }

    return 'customer';
  }

  void handleNotificationData(
    Map<String, dynamic> data,
    String title,
    String body,
  ) {
    final String rawOrderId = (data['order_id'] ??
            data['orderId'] ??
            data['related_id'] ??
            '')
        .toString()
        .trim();
    final String? orderId = rawOrderId.isNotEmpty
        ? rawOrderId
        : _extractOrderIdFromNotification(title, body);

    final String eventType = (data['type'] ??
            data['event_type'] ??
            data['screen'] ??
            data['route'] ??
            data['target'] ??
            '')
        .toString()
        .trim()
        .toLowerCase();

    final String chatId =
        (data['chat_id'] ?? data['chatId'] ?? '').toString().trim();

    final String resolvedRole = resolveStoredOrActiveRole(data);
    final String combinedText = '$title $body'.toLowerCase();

    final bool isChatNotification = eventType.contains('chat') ||
        eventType.contains('message') ||
        chatId.isNotEmpty ||
        title.contains('رسالة جديدة') ||
        body.contains('رسالة جديدة');

    if (isChatNotification &&
        ((orderId != null && orderId.isNotEmpty) || chatId.isNotEmpty)) {
      final String targetChat =
          (data['target_chat']?.toString().trim().isNotEmpty == true)
              ? data['target_chat'].toString().trim()
              : (resolvedRole == 'courier'
                  ? 'admin_courier'
                  : 'unified_order_chat');
      pushRouteSafely(
        MaterialPageRoute(
          builder: (context) => ChatScreen(
            orderId:
                (orderId != null && orderId.isNotEmpty) ? orderId : chatId,
            userRole: resolvedRole,
            targetChat: targetChat,
          ),
        ),
      );
      return;
    }

    final bool isPricingNotification = eventType.contains('pricing') ||
        eventType.contains('price') ||
        eventType.contains('quote') ||
        combinedText.contains('تسعير') ||
        combinedText.contains('سعر') ||
        combinedText.contains('رسوم التوصيل');

    final bool isCourierTarget = eventType.contains('courier') ||
        eventType.contains('delivery') ||
        resolvedRole == 'courier' ||
        combinedText.contains('مندوب');

    final bool isAdminTarget = eventType.contains('admin') ||
        resolvedRole == 'admin' ||
        combinedText.contains('مشرف') ||
        combinedText.contains('إدارة');

    final bool isTrackingNotification = eventType.contains('track') ||
        eventType.contains('on_the_way') ||
        eventType.contains('ontheway') ||
        eventType.contains('arrived') ||
        combinedText.contains('في الطريق') ||
        combinedText.contains('وصل المندوب') ||
        combinedText.contains('تتبع');

    // 1. إشعار التسعير:
    if (isPricingNotification) {
      if (resolvedRole == 'admin') {
        pushRouteSafely(
          MaterialPageRoute(builder: (context) => const AdminScreen()),
        );
        return;
      }
      if (resolvedRole == 'courier') {
        pushRouteSafely(
          MaterialPageRoute(builder: (context) => const CourierScreen()),
        );
        return;
      }
      // للعميل: التوجه إلى تبويب "طلباتي" في HomeScreen ليراجع ويوافق على التسعيرة
      pushRouteSafely(
        MaterialPageRoute(
          builder: (context) => const HomeScreen(initialTabIndex: 2),
        ),
      );
      return;
    }

    // 2. توجيه حسب الدور أو نوع الإشعار عند وجود رقم طلب:
    if (orderId != null && orderId.isNotEmpty) {
      if (resolvedRole == 'admin' || isAdminTarget) {
        pushRouteSafely(
          MaterialPageRoute(builder: (context) => const AdminScreen()),
        );
        return;
      }

      if (resolvedRole == 'courier' || isCourierTarget) {
        pushRouteSafely(
          MaterialPageRoute(builder: (context) => const CourierScreen()),
        );
        return;
      }

      if (isTrackingNotification) {
        pushRouteSafely(
          MaterialPageRoute(
            builder: (context) => OrderTrackingScreen(orderIdParam: orderId),
          ),
        );
        return;
      }

      // للعميل في إشعارات الطلبات/التحديثات العامة: يفتح "طلباتي" (تبويب 2)
      pushRouteSafely(
        MaterialPageRoute(
          builder: (context) => const HomeScreen(initialTabIndex: 2),
        ),
      );
      return;
    }

    // 3. إذا لم يوجد رقم طلب ولكن الإشعار موجه لدور معين أو شاشة:
    if (resolvedRole == 'admin' || isAdminTarget) {
      pushRouteSafely(
        MaterialPageRoute(builder: (context) => const AdminScreen()),
      );
      return;
    }

    if (resolvedRole == 'courier' || isCourierTarget) {
      pushRouteSafely(
        MaterialPageRoute(builder: (context) => const CourierScreen()),
      );
      return;
    }

    if (eventType.contains('orders') ||
        eventType.contains('my_orders') ||
        combinedText.contains('طلباتي')) {
      pushRouteSafely(
        MaterialPageRoute(
          builder: (context) => const HomeScreen(initialTabIndex: 2),
        ),
      );
      return;
    }

    if (eventType.contains('cart') || combinedText.contains('السلة')) {
      pushRouteSafely(
        MaterialPageRoute(
          builder: (context) => const HomeScreen(initialTabIndex: 1),
        ),
      );
      return;
    }

    // 4. أي إشعار آخر بدون رقم طلب يفتح شاشة الإشعارات:
    pushRouteSafely(
      MaterialPageRoute(builder: (context) => const NotificationsScreen()),
    );
  }

  try {
    await NotificationService.initialize(
      onExternalNotification: (item) {
        final Map<String, dynamic> mergedData = <String, dynamic>{};
        if (item['additionalData'] is Map) {
          mergedData.addAll(
            Map<String, dynamic>.from(item['additionalData'] as Map),
          );
        }
        final String? dedupeKey = item['dedupe_key']?.toString();
        if (dedupeKey != null && dedupeKey.isNotEmpty) {
          mergedData['dedupe_key'] = dedupeKey;
        }

        appState.recordExternalPushNotification(
          title: (item['title'] ?? 'إشعار جديد').toString(),
          body: (item['body'] ?? '').toString(),
          data: mergedData.isEmpty ? null : mergedData,
        );
      },
    );
  } catch (e) {
    debugPrint('⚠️ خطأ في تهيئة NotificationService: $e');
  }

  try {
    await FcmPushService.initialize(
      onNotificationTap: (payload) {
        final String title = (payload['title'] ?? 'إشعار جديد').toString();
        final String body = (payload['body'] ?? '').toString();
        appState.recordExternalPushNotification(
          title: title,
          body: body,
          data: payload,
        );
        handleNotificationData(payload, title, body);
      },
      onForegroundMessage: (messageData) {
        final String title = (messageData['title'] ?? 'إشعار جديد').toString();
        final String body = (messageData['body'] ?? '').toString();
        appState.recordExternalPushNotification(
          title: title,
          body: body,
          data: messageData,
        );
      },
    );
  } catch (e) {
    debugPrint('⚠️ خطأ في تهيئة إشعارات FCM: $e');
  }

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: appState),
      ],
      child: FastApp(
        hasSeenOnboarding: hasSeenOnboarding,
        appState: appState,
      ),
    ),
  );

  WidgetsBinding.instance.addPostFrameCallback((_) {
    unawaited(FcmPushService.requestPermissionSafe());
    Future.delayed(const Duration(milliseconds: 900), () {
      unawaited(appState.syncFcmTokenForCurrentUsers());
    });
  });
}

String? _extractOrderIdFromNotification(String title, String body) {
  final RegExp regExp = RegExp(r'(?:طلب|#)\s*(\d+)');
  final match = regExp.firstMatch('$title $body');
  if (match != null && match.groupCount >= 1) {
    return match.group(1);
  }
  return null;
}

class FastApp extends StatefulWidget {
  final bool hasSeenOnboarding;
  final AppState appState;

  const FastApp({
    super.key,
    required this.hasSeenOnboarding,
    required this.appState,
  });

  @override
  State<FastApp> createState() => _FastAppState();
}

class _FastAppState extends State<FastApp> with WidgetsBindingObserver {
  Timer? _connectionWatchdogTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _connectionWatchdogTimer = Timer.periodic(
      const Duration(minutes: 2),
      (_) => _keepRealtimeAndTokensAlive(widget.appState),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _keepRealtimeAndTokensAlive(widget.appState);
    }
  }

  @override
  void dispose() {
    _connectionWatchdogTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Selector<AppState, bool>(
      selector: (_, state) => state.isDarkMode,
      builder: (context, isDarkMode, _) {
        return MaterialApp(
          title: 'Fast',
          debugShowCheckedModeBanner: false,
          navigatorKey: navigatorKey,
          builder: (context, child) => AppMaintenanceGate(
            appState: widget.appState,
            child: child ?? const SizedBox.shrink(),
            onAdminLogin: () async {
              await navigatorKey.currentState?.push<void>(
                MaterialPageRoute<void>(
                  builder: (_) => const AdminLoginScreen(),
                ),
              );
            },
          ),
          themeMode: isDarkMode ? ThemeMode.dark : ThemeMode.light,
          theme: ThemeData(
            brightness: Brightness.light,
            scaffoldBackgroundColor: Colors.grey[100],
            primaryColor: Colors.amber,
            colorScheme: const ColorScheme.light(
              primary: Colors.amber,
              secondary: Colors.amber,
              surface: Colors.white,
            ),
          ),
          darkTheme: ThemeData(
            brightness: Brightness.dark,
            scaffoldBackgroundColor: const Color(0xFF121212),
            primaryColor: Colors.amber,
            colorScheme: const ColorScheme.dark(
              primary: Colors.amber,
              secondary: Colors.amber,
              surface: Color(0xFF1E1E1E),
            ),
            appBarTheme: const AppBarTheme(
              backgroundColor: Color(0xFF1E1E1E),
              foregroundColor: Colors.amber,
            ),
          ),
          home: widget.hasSeenOnboarding
              ? const SplashScreen()
              : const OnboardingScreen(),
        );
      },
    );
  }
}
