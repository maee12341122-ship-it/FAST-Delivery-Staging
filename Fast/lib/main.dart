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
import 'screens/notifications_screen.dart';

final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final prefs = await SharedPreferences.getInstance();
  final bool hasSeenOnboarding = prefs.getBool('has_seen_onboarding') ?? false;

  try {
    await Supabase.initialize(
      url: 'https://pzokmpthkpuofrntufyp.supabase.co',
      anonKey: 'sb_publishable_uI01Ippgs8yXi9k18JO8DQ_Zm74RqQf',
    );
  } catch (e) {
    debugPrint('⚠️ خطأ في اتصال Supabase: $e');
  }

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

    final String explicitRole =
        (data['user_role'] ?? data['userRole'] ?? data['role'] ?? '')
            .toString()
            .trim()
            .toLowerCase();

    final String resolvedRole = explicitRole.isNotEmpty
        ? explicitRole
        : (appState.isAdminLoggedIn
            ? 'admin'
            : (appState.currentCourier != null ? 'courier' : 'customer'));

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
      if (isTrackingNotification) {
        pushRouteSafely(
          MaterialPageRoute(
            builder: (context) => OrderTrackingScreen(orderIdParam: orderId),
          ),
        );
        return;
      }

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

  unawaited(FcmPushService.requestPermissionSafe());

  Future.delayed(const Duration(milliseconds: 600), () {
    unawaited(appState.syncFcmTokenForCurrentUsers());
  });

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: appState),
      ],
      child: FastApp(hasSeenOnboarding: hasSeenOnboarding),
    ),
  );
}

String? _extractOrderIdFromNotification(String title, String body) {
  final RegExp regExp = RegExp(r'(?:طلب|#)\s*(\d+)');
  final match = regExp.firstMatch('$title $body');
  if (match != null && match.groupCount >= 1) {
    return match.group(1);
  }
  return null;
}

class FastApp extends StatelessWidget {
  final bool hasSeenOnboarding;
  const FastApp({super.key, required this.hasSeenOnboarding});

  @override
  Widget build(BuildContext context) {
    final appState = Provider.of<AppState>(context);

    return MaterialApp(
      title: 'Fast',
      debugShowCheckedModeBanner: false,
      navigatorKey: navigatorKey,
      themeMode: appState.isDarkMode ? ThemeMode.dark : ThemeMode.light,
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
      home: hasSeenOnboarding ? const SplashScreen() : const OnboardingScreen(),
    );
  }
}
