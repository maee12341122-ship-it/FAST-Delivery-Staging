// ملف: lib/services/offline_service.dart (الخطوة 3 - مزامنة آمنة عند ضعف أو انقطاع الشبكة)
import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

class OfflineService {
  static const String _cachedOrdersKey = 'cached_orders_key';
  static const String _cachedCartKey = 'cached_cart_key';

  static Future<void> cacheOrders(List orders) async {
    final prefs = await SharedPreferences.getInstance();
    final encodedData = jsonEncode(orders);
    await prefs.setString(_cachedOrdersKey, encodedData);
  }

  static Future<List<Map<String, dynamic>>> getCachedOrders() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final encodedData = prefs.getString(_cachedOrdersKey);
      if (encodedData == null || encodedData.trim().isEmpty) return [];
      final decoded = jsonDecode(encodedData);
      if (decoded is! List) return [];
      return decoded
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> cacheCart(List cartItems) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_cachedCartKey, jsonEncode(cartItems));
  }

  static Future<List<Map<String, dynamic>>> getCachedCart() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final encodedData = prefs.getString(_cachedCartKey);
      if (encodedData == null || encodedData.trim().isEmpty) return [];
      final decoded = jsonDecode(encodedData);
      if (decoded is! List) return [];
      return decoded
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList();
    } catch (_) {
      return [];
    }
  }
}
