import 'dart:async';
import 'dart:convert';
import '../services/fcm_push_service.dart';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:share_plus/share_plus.dart';
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';
import '../models/cart_item_model.dart';
import '../models/product_model.dart';
import '../models/address_model.dart';
import '../models/delivery_model.dart';
import '../services/notification_service.dart';
import '../services/reliable_push_service.dart';
import '../services/api_service.dart';
import '../utils/order_text_utils.dart';
import '../utils/customer_order_code.dart';

typedef JsonMap = Map<String, dynamic>;
typedef JsonMapNullable = Map<String, dynamic>?;
typedef JsonList = List<Map<String, dynamic>>;

bool parseBoolValue(dynamic value, {required bool fallback}) {
  if (value == null) return fallback;
  if (value is bool) return value;
  if (value is num) return value != 0;
  final s = value.toString().trim().toLowerCase();
  if (s == 'true' || s == '1' || s == 'yes' || s == 'open') return true;
  if (s == 'false' || s == '0' || s == 'no' || s == 'closed') return false;
  return fallback;
}

class LocalStorageService {
  static Database? _database;

  Future<Database> get database async {
    if (_database != null) return _database!;
    _database = await _initDB('fast_delivery_local.db');
    return _database!;
  }

  Future<Database> _initDB(String filePath) async {
    final dbPath = await getDatabasesPath();
    final path = join(dbPath, filePath);

    return await openDatabase(
      path,
      version: 2,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE local_products (
            id TEXT PRIMARY KEY,
            name TEXT,
            description TEXT,
            restaurant_name TEXT,
            price REAL,
            category TEXT,
            sub_category TEXT,
            available INTEGER,
            image_url TEXT,
            unit TEXT,
            is_variable_price INTEGER
          )
        ''');
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await db.execute(
            "ALTER TABLE local_products ADD COLUMN sub_category TEXT DEFAULT ''",
          );
        }
      },
    );
  }

  Future<void> cacheProducts(List<dynamic> productsList) async {
    try {
      final db = await database;
      final batch = db.batch();
      for (final p in productsList) {
        if (p is! Map) continue;
        final id = (p['id'] ?? '').toString().trim();
        if (id.isEmpty) continue;
        batch.insert(
          'local_products',
          {
            'id': id,
            'name': (p['name'] ?? '').toString(),
            'description': (p['description'] ?? '').toString(),
            'restaurant_name': (p['restaurant_name'] ?? 'متجر عام').toString(),
            'price': double.tryParse(p['price']?.toString() ?? '') ?? 0.0,
            'category': (p['category'] ?? 'المطاعم').toString(),
            'sub_category': (p['sub_category'] ?? '').toString(),
            'available': parseBoolValue(p['available'], fallback: true) ? 1 : 0,
            'image_url': (p['image_url'] ?? '').toString(),
            'unit': (p['unit'] ?? 'حبة').toString(),
            'is_variable_price':
                parseBoolValue(p['is_variable_price'], fallback: false) ? 1 : 0,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    } catch (e) {
      debugPrint('خطأ في تخزين المنتجات محلياً: $e');
    }
  }

  Future<List<ProductModel>> getCachedProducts() async {
    try {
      final db = await database;
      final result = await db.query('local_products');
      return result.map((p) {
        return ProductModel(
          id: p['id']?.toString() ?? '',
          name: p['name']?.toString() ?? '',
          description: p['description']?.toString() ?? '',
          restaurantName: p['restaurant_name']?.toString() ?? 'متجر عام',
          price: double.tryParse(p['price']?.toString() ?? '') ?? 0.0,
          category: p['category']?.toString() ?? 'المطاعم',
          subCategory: p['sub_category']?.toString() ?? '',
          available: p['available'] == 1,
          imageUrl: p['image_url']?.toString() ?? '',
          unit: p['unit']?.toString() ?? 'حبة',
          isVariablePrice: p['is_variable_price'] == 1,
        );
      }).toList();
    } catch (e) {
      debugPrint('خطأ في قراءة المنتجات المحلية: $e');
      return [];
    }
  }
}

class AppState extends ChangeNotifier {
  final SupabaseClient supabase = Supabase.instance.client;
  final LocalStorageService _localStorage = LocalStorageService();
  final http.Client _httpClient = http.Client();

  SharedPreferences? _prefsInstance;
  Future<SharedPreferences> _getPrefs() async {
    return _prefsInstance ??= await SharedPreferences.getInstance();
  }

  StreamSubscription<AuthState>? _authSub;
  StreamSubscription<List<Map<String, dynamic>>>? _settingsSub;
  StreamSubscription<List<Map<String, dynamic>>>? _storeSettingsSub;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  RealtimeChannel? _ordersChannel;
  RealtimeChannel? _messagesChannel;
  RealtimeChannel? _notificationsChannel;
  RealtimeChannel? _couriersChannel;
  Timer? _ordersResyncTimer;
  Timer? _messagesResyncTimer;
  Timer? _notifyDebounceTimer;
  bool _hasPendingNotify = false;
  DateTime? _lastPolledMessageTimestamp;

  static const Duration _fastNetworkTimeout = Duration(seconds: 12);
  static const Duration _authTimeout = Duration(seconds: 12);
  static const bool _useSandboxOtpProvider = false;

  static const String _supportLocalPhone = '780000000';
  static const String _supportInternationalPhone = '967780000000';
  static const String _favoritesStorageKey = 'fast_favorite_product_ids';
  static const String _verifiedOtpPhoneKey = 'fast_verified_otp_phone';

  bool _isDisposed = false;
  bool _isCreatingOrder = false;
  bool _isSilentRefreshingOrders = false;
  bool _isPollingMessages = false;
  String? _lastOrderFingerprint;
  DateTime? _lastOrderSentAt;
  bool _isManualAuthInProgress = false;
  String? _activeCourierUsernameHint;
  dynamic _activeAdminRowId;
  String? _lastAttendanceCheckDateKey;
  bool? _lastAttendanceStoreOpenState;
  String? _verifiedOtpPhone;
  final List<String> _seenNotificationOrder = <String>[];
  final Set<String> _seenNotificationKeys = <String>{};
  final Map<String, DateTime> _recentDispatchTimestamps = <String, DateTime>{};
  final Map<String, DateTime> _recentOrderStatusNotifTimestamps =
      <String, DateTime>{};

  final Map<String, String> _logoLookupCache = <String, String>{};
  final Map<String, List<ProductModel>> _categoryProductsCache =
      <String, List<ProductModel>>{};
  final Map<String, List<String>> _subCategoriesCache =
      <String, List<String>>{};

  List<Map<String, dynamic>> orders = [];

  Map<String, int> productOrderCounts = {};
  Map<String, int> storeOrderCounts = {};
  Map<String, int> categoryOrderCounts = {};

  final Set<int> ratedCourierOrderIds = <int>{};
  final Map<int, int> ratedCourierOrderStars = <int, int>{};
  Map<String, Map<String, dynamic>> courierRatingsCache = {};
  Map<String, List<Map<String, dynamic>>> courierReviewsCache = {};

  AppState() {
    unawaited(_initializeApplicationState());
    _initAuthListener();
  }

  // =========================================================================
  // دوال التحقق من أرقام الجوال وإغلاق ثغرة الأرقام الوهمية و OTP
  // =========================================================================

  String? get verifiedOtpPhone => _verifiedOtpPhone;

  bool isPhoneOtpVerified(String? phone) {
    final clean = _normalizePhone(phone ?? '');
    if (clean.isEmpty || _verifiedOtpPhone == null) return false;
    return clean == _verifiedOtpPhone;
  }

  /// يتحقق من أن رقم الجوال رقم حقيقي وصالح (أرقام الجوال اليمنية 9 أرقام تبدأ بـ 70,71,73,77,78 أو أرقام دولية صالحة)
  /// ويرفض الأرقام الوهمية المتكررة أو المتسلسلة أو الفارغة.
  bool isValidCustomerPhone(String? rawPhone) {
    final clean = _normalizePhone(rawPhone ?? '');
    if (clean.isEmpty) return false;
    if (!RegExp(r'^\d+$').hasMatch(clean)) return false;

    // رفض الأرقام ذات التكرار الكامل مثل 777777777 أو 000000000
    if (RegExp(r'^(\d)\1+$').hasMatch(clean)) return false;

    // رفض الأرقام المتسلسلة الوهمية الشائعة
    const dummySequences = {
      '123456789',
      '987654321',
      '012345678',
      '777777777',
      '788888888',
      '733333333',
      '711111111',
      '700000000',
      '770000000',
      '780000000',
      '730000000',
      '710000000',
      '771234567',
      '781234567',
      '731234567',
      '711234567',
      '701234567',
    };
    if (dummySequences.contains(clean)) return false;

    // أرقام الجوال اليمنية المحلية (9 أرقام تبدأ بـ 70 أو 71 أو 73 أو 77 أو 78)
    if (clean.length == 9) {
      return RegExp(r'^(70|71|73|77|78)\d{7}$').hasMatch(clean);
    }

    // أرقام دولية صالحة (من 10 إلى 15 رقماً)
    return clean.length >= 10 && clean.length <= 15;
  }

  String _validateAndNormalizePhone(String? rawPhone) {
    final clean = _normalizePhone(rawPhone ?? '');
    if (!isValidCustomerPhone(clean)) {
      throw Exception(
        'رقم الجوال غير صحيح أو وهمي. يرجى إدخال رقم جوال حقيقي مكوّن من 9 أرقام (مثل 77xxxxxxx).',
      );
    }
    return clean;
  }

  Future<void> _setVerifiedOtpPhone(String? phone) async {
    final clean = (phone == null || phone.trim().isEmpty)
        ? null
        : _normalizePhone(phone);
    _verifiedOtpPhone = clean;
    final prefs = await _getPrefs();
    if (clean != null && clean.isNotEmpty) {
      await prefs.setString(_verifiedOtpPhoneKey, clean);
    } else {
      await prefs.remove(_verifiedOtpPhoneKey);
    }
  }

  Future<void> _loadVerifiedOtpPhoneFromPrefs() async {
    try {
      final prefs = await _getPrefs();
      final saved = prefs.getString(_verifiedOtpPhoneKey);
      if (saved != null && isValidCustomerPhone(saved)) {
        _verifiedOtpPhone = _normalizePhone(saved);
      } else {
        _verifiedOtpPhone = null;
      }
    } catch (_) {
      _verifiedOtpPhone = null;
    }
  }

  /// إرسال رمز OTP لتغيير أو تأكيد رقم الهاتف
  Future<JsonMap> sendPhoneChangeOtp(String newPhone) async {
    final cleanNewPhone = _validateAndNormalizePhone(newPhone);
    return await requestOtpForPhone(cleanNewPhone);
  }

  /// تأكيد رمز OTP وتحديث رقم الهاتف والملف الشخصي بشكل موثق
  Future<bool> confirmPhoneChangeWithOtp({
    required String newPhone,
    required String otpCode,
    String? name,
    String? address,
  }) async {
    final cleanNewPhone = _validateAndNormalizePhone(newPhone);
    final code = otpCode.trim();
    if (code.length < 4) {
      throw Exception('يرجى إدخال رمز التحقق OTP الصحيح.');
    }

    final ok = await verifyOtpAndLogin(cleanNewPhone, code);
    if (!ok) return false;

    final resolvedName =
        (name ?? userProfile?['name']?.toString() ?? '').trim();
    final resolvedAddress =
        (address ?? userProfile?['address']?.toString() ?? '').trim();

    userProfile = {
      ...?userProfile,
      'phone': cleanNewPhone,
      if (name != null) 'name': resolvedName,
      if (address != null) 'address': resolvedAddress,
      'city': currentCity,
    };
    _syncNotificationServiceContext();
    await _persistUserSessionToPrefs(userProfile!);

    try {
      await supabase
          .from('customers')
          .upsert({
            'phone': cleanNewPhone,
            'name': resolvedName,
            'address': resolvedAddress,
          }, onConflict: 'phone')
          .timeout(_authTimeout);
    } catch (e) {
      debugPrint('خطأ في تحديث رقم العميل الموثق: $e');
    }

    _safeNotifyListeners(immediate: true);
    return true;
  }

  void _invalidateCatalogCaches() {
    _logoLookupCache.clear();
    _categoryProductsCache.clear();
    _subCategoriesCache.clear();
  }

  void _safeNotifyListeners({bool immediate = false}) {
    if (_isDisposed) return;
    if (immediate) {
      _notifyDebounceTimer?.cancel();
      _hasPendingNotify = false;
      notifyListeners();
      return;
    }
    _hasPendingNotify = true;
    if (_notifyDebounceTimer?.isActive ?? false) return;
    _notifyDebounceTimer = Timer(const Duration(milliseconds: 16), () {
      if (!_isDisposed && _hasPendingNotify) {
        _hasPendingNotify = false;
        notifyListeners();
      }
    });
  }

  @override
  void dispose() {
    _isDisposed = true;
    _notifyDebounceTimer?.cancel();
    _ordersResyncTimer?.cancel();
    _messagesResyncTimer?.cancel();
    if (_authSub != null) unawaited(_authSub!.cancel());
    if (_settingsSub != null) unawaited(_settingsSub!.cancel());
    if (_storeSettingsSub != null) unawaited(_storeSettingsSub!.cancel());
    if (_connectivitySub != null) unawaited(_connectivitySub!.cancel());
    if (_ordersChannel != null) {
      unawaited(supabase.removeChannel(_ordersChannel!));
    }
    if (_messagesChannel != null) {
      unawaited(supabase.removeChannel(_messagesChannel!));
    }
    if (_notificationsChannel != null) {
      unawaited(supabase.removeChannel(_notificationsChannel!));
    }
    if (_couriersChannel != null) {
      unawaited(supabase.removeChannel(_couriersChannel!));
    }
    _httpClient.close();
    super.dispose();
  }

  // =========================================================================
  // دوال الاتصال المباشر بـ Supabase Edge Functions المحمية
  // =========================================================================

  Future<JsonMap> _invokeEdgeFunction(
    String functionName,
    JsonMap body, {
    Duration timeout = _fastNetworkTimeout,
  }) async {
    final response = await supabase.functions
        .invoke(
          functionName,
          body: body,
        )
        .timeout(timeout);

    final rawData = response.data;
    JsonMap parsedMap = <String, dynamic>{};

    if (rawData is Map) {
      parsedMap = Map<String, dynamic>.from(rawData);
    } else if (rawData is String && rawData.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawData);
        if (decoded is Map) {
          parsedMap = Map<String, dynamic>.from(decoded);
        }
      } catch (_) {}
    }

    if (response.status < 200 ||
        response.status >= 300 ||
        parsedMap['success'] == false) {
      final err = (parsedMap['error'] ??
              parsedMap['message'] ??
              'فشل تنفيذ العملية عبر الخادم (${response.status})')
          .toString();
      throw Exception(err);
    }

    return parsedMap;
  }

  Future<JsonMap> trackOrderViaEdge(String trackingCode) async {
    final cleanCode = trackingCode.trim().toUpperCase();
    final phone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
    if (cleanCode.isEmpty || phone.isEmpty) {
      throw Exception('يرجى تسجيل الدخول والتحقق من رمز التتبع.');
    }
    final res = await _invokeEdgeFunction('track-order', {
      'tracking_code': cleanCode,
      'trackingCode': cleanCode,
      'phone': phone,
    });
    if (res['order'] is Map) {
      final orderMap = _normalizeOrderFinancials(res['order'] as Map);
      _upsertOrderInList(orderMap);
      _safeNotifyListeners();
      return orderMap;
    }
    return res;
  }

  Future<List<Map<String, dynamic>>> _fetchCustomerOrdersScoped() async {
    final myPhone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
    if (myPhone.isEmpty) return [];

    try {
      final res = await _invokeEdgeFunction('customer-orders', {
        'phone': myPhone,
      });
      if (res['orders'] is List) {
        return List<Map<String, dynamic>>.from(
          (res['orders'] as List).whereType<Map>().map(_normalizeOrderFinancials),
        );
      }
    } catch (_) {}

    try {
      final formattedPhone = '+967$myPhone';
      final zeroPhone = '0$myPhone';
      final rows = await supabase
          .from('orders')
          .select()
          .or('phone.eq.$myPhone,phone.eq.$formattedPhone,phone.eq.$zeroPhone')
          .order('created_at', ascending: false)
          .limit(50)
          .timeout(_fastNetworkTimeout);
      return List<Map<String, dynamic>>.from(rows)
          .map(_normalizeOrderFinancials)
          .toList();
    } catch (_) {}

    final savedCode = (lastOrderTrackingCode ?? '').trim();
    if (savedCode.isNotEmpty) {
      try {
        final tracked = await trackOrderViaEdge(savedCode);
        if (tracked.isNotEmpty) {
          return [tracked];
        }
      } catch (_) {}
    }

    return customerOrders;
  }

  bool _isChatCurrentlyOpen(String orderId) {
    final clean = orderId.trim();
    if (clean.isEmpty) return false;
    final activeId =
        NotificationService.activeChatOrderId?.toString().trim() ?? '';
    return activeId.isNotEmpty && activeId == clean;
  }

  String _formatChatNotificationPreview(String rawText) {
    final trimmed = rawText.trim();
    const imagePrefixes = ['[[IMG_URL]]', '[[IMG_B64]]', '[IMG]', '[IMAGE]'];
    for (final prefix in imagePrefixes) {
      if (trimmed.startsWith(prefix)) {
        final rest = trimmed.substring(prefix.length);
        final nl = rest.indexOf('\n');
        final caption = nl == -1 ? '' : rest.substring(nl + 1).trim();
        return caption.isNotEmpty
            ? '📷 أرسل صورة: $caption'
            : '📷 أرسل صورة في المحادثة';
      }
    }

    if (trimmed.startsWith('data:image/')) {
      return '📷 أرسل صورة في المحادثة';
    }

    final lines = trimmed.split('\n');
    final firstLine = lines.first.trim();
    final lowerFirst = firstLine.toLowerCase();
    final looksLikeImageUrl = (lowerFirst.startsWith('http://') ||
            lowerFirst.startsWith('https://')) &&
        (lowerFirst.contains('/storage/v1/object/public/') ||
            lowerFirst.endsWith('.jpg') ||
            lowerFirst.endsWith('.jpeg') ||
            lowerFirst.endsWith('.png') ||
            lowerFirst.endsWith('.webp') ||
            lowerFirst.contains('.jpg?') ||
            lowerFirst.contains('.jpeg?') ||
            lowerFirst.contains('.png?') ||
            lowerFirst.contains('.webp?'));

    if (looksLikeImageUrl) {
      final caption = lines.length > 1 ? lines.sublist(1).join(' ').trim() : '';
      return caption.isNotEmpty
          ? '📷 أرسل صورة: $caption'
          : '📷 أرسل صورة في المحادثة';
    }

    return trimmed;
  }

  Map<String, double>? _sanitizeLatLngPair(double? rawA, double? rawB) {
    if (rawA == null || rawB == null) return null;
    if (rawA == 0.0 || rawB == 0.0) return null;
    if (!rawA.isFinite || !rawB.isFinite) return null;

    double lat = rawA;
    double lng = rawB;

    final bool aLooksLikeLngInYemen = lat >= 41.0 && lat <= 56.0;
    final bool bLooksLikeLatInYemen = lng >= 11.0 && lng <= 20.0;
    if (aLooksLikeLngInYemen && bLooksLikeLatInYemen) {
      lat = rawB;
      lng = rawA;
    } else if (lat.abs() > 90 && lng.abs() <= 90) {
      lat = rawB;
      lng = rawA;
    }

    if (lat.abs() > 90 || lng.abs() > 180) return null;
    return {'latitude': lat, 'longitude': lng};
  }

  /// تحويل الأرقام العربية/الفارسية والفاصلة العشرية العربية إلى أرقام لاتينية
  /// حتى لا تفشل قراءة الإحداثيات إذا كُتبت بلوحة مفاتيح عربية.
  String _normalizeDigitsForCoords(String input) {
    const arabicIndic = '٠١٢٣٤٥٦٧٨٩';
    const persian = '۰۱۲۳۴۵۶۷۸۹';
    final buf = StringBuffer();
    for (final rune in input.runes) {
      final ch = String.fromCharCode(rune);
      final a = arabicIndic.indexOf(ch);
      final p = persian.indexOf(ch);
      if (a != -1) {
        buf.write(a);
      } else if (p != -1) {
        buf.write(p);
      } else if (ch == '٫') {
        buf.write('.');
      } else {
        buf.write(ch);
      }
    }
    return buf.toString();
  }

  /// عدد الخانات العشرية (يُستخدم لتفضيل الإحداثية الأدق عند تكرار نفس الموقع).
  int _decimalPlaces(String raw) {
    final i = raw.indexOf('.');
    return i == -1 ? 0 : raw.length - i - 1;
  }

  List<Map<String, double>> extractAllCoordinatesFromAddress(String? address) {
    if (address == null || address.trim().isEmpty) return const [];
    final text = _normalizeDigitsForCoords(address.trim());
    final results = <Map<String, double>>[];
    final precision = <int>[];

    final patterns = <RegExp>[
      RegExp(
        r'(?:q=|@|ll=|center=|destination=)([-+]?\d{1,2}\.\d+)\s*[,،]\s*([-+]?\d{1,3}\.\d+)',
        caseSensitive: false,
      ),
      // (?<![\d.]) تمنع قص رقم أطول (مثل 113.12 → 13.12) فتتحول الإحداثية لموقع خاطئ.
      RegExp(
        r'(?<![\d.])([-+]?\d{1,2}\.\d{3,})\s*[,،]\s*([-+]?\d{1,3}\.\d{3,})(?![\d])',
      ),
    ];

    for (final regex in patterns) {
      for (final match in regex.allMatches(text)) {
        if (match.groupCount >= 2) {
          final rawA = match.group(1) ?? '';
          final rawB = match.group(2) ?? '';
          final clean = _sanitizeLatLngPair(
            double.tryParse(rawA),
            double.tryParse(rawB),
          );
          if (clean == null) continue;
          final digits = _decimalPlaces(rawA) < _decimalPlaces(rawB)
              ? _decimalPlaces(rawA)
              : _decimalPlaces(rawB);

          // نفس الموقع مكرر بدقتين مختلفتين (مثل 6 خانات و4 خانات): نُبقي الأدق.
          // 0.00006 درجة ≈ 6.6 متر وهو أقصى فرق ممكن بسبب التقريب إلى 4 خانات.
          final existingIndex = results.indexWhere(
            (item) =>
                (item['latitude']! - clean['latitude']!).abs() < 0.00006 &&
                (item['longitude']! - clean['longitude']!).abs() < 0.00006,
          );
          if (existingIndex == -1) {
            results.add(clean);
            precision.add(digits);
          } else if (digits > precision[existingIndex]) {
            results[existingIndex] = clean;
            precision[existingIndex] = digits;
          }
        }
      }
    }
    return results;
  }

  Map<String, double>? extractCoordinatesFromAddress(String? address) {
    final all = extractAllCoordinatesFromAddress(address);
    return all.isNotEmpty ? all.first : null;
  }

  /// يبحث عن إحداثيات تخص القسم المسمّى بالكلمة المفتاحية فقط.
  /// الإصلاح: كان يأخذ أول إحداثية في بقية النص كله، فإذا كان القسم بلا إحداثيات
  /// (مثل نقطة استلام مكتوبة نصاً) كانت تُؤخذ إحداثيات القسم التالي (التسليم)
  /// ويذهب المندوب لموقع خاطئ. الآن يتوقف البحث عند نهاية السطر أو الفاصل ➡️/⬅️.
  Map<String, double>? _extractCoordsAfterKeyword(String text, String keyword) {
    final normalized = _normalizeDigitsForCoords(text);
    int from = 0;
    while (true) {
      final idx = normalized.indexOf(keyword, from);
      if (idx == -1) return null;
      from = idx + keyword.length;

      var slice = normalized.substring(from);
      var end = slice.length;
      for (final stop in const ['\n', '➡️', '⬅️']) {
        final i = slice.indexOf(stop);
        if (i != -1 && i < end) end = i;
      }
      slice = slice.substring(0, end);

      final match = RegExp(
        r'(?<![\d.])([-+]?\d{1,2}\.\d{3,})\s*[,،\s]+\s*([-+]?\d{1,3}\.\d{3,})(?![\d])',
      ).firstMatch(slice);
      if (match != null && match.groupCount >= 2) {
        final found = _sanitizeLatLngPair(
          double.tryParse(match.group(1) ?? ''),
          double.tryParse(match.group(2) ?? ''),
        );
        if (found != null) return found;
      }
    }
  }

  /// هل يحتوي النص على قسم مسمّى (بغض النظر عن وجود إحداثيات فيه)؟
  bool _hasLabeledSection(String text, List<String> keywords) {
    for (final kw in keywords) {
      if (text.contains(kw)) return true;
    }
    return false;
  }

  Map<String, double>? extractPickupCoordinatesFromOrder(Map order) {
    final pickupDirect = _sanitizeLatLngPair(
      double.tryParse(
          (order['pickup_lat'] ?? order['pickup_latitude'] ?? '').toString()),
      double.tryParse(
          (order['pickup_lng'] ?? order['pickup_longitude'] ?? '').toString()),
    );
    if (pickupDirect != null) return pickupDirect;

    final desc =
        '${order['items_description'] ?? ''} ${order['items_desc'] ?? ''} ${order['notes'] ?? ''}';
    // نبدأ بالأقسام الأكثر دقة ثم الأعم، والبحث محصور في سطر القسم نفسه.
    const pickupKeywords = ['مكان الاستلام', 'الاستلام', 'من:'];
    for (final kw in pickupKeywords) {
      final found = _extractCoordsAfterKeyword(desc, kw);
      if (found != null) return found;
    }

    // إذا كان للطلب قسم "مكان الاستلام" لكنه نص بلا إحداثيات، فلا نرجع
    // إحداثيات التسليم بالخطأ؛ نرجع null ليُفتح البحث النصي لنقطة الاستلام.
    if (_hasLabeledSection(desc, const ['مكان الاستلام'])) return null;

    final allInDesc = extractAllCoordinatesFromAddress(desc);
    if (allInDesc.isNotEmpty) return allInDesc.first;
    return null;
  }

  Map<String, double>? extractDropoffCoordinatesFromOrder(Map order) {
    final directDropoff = _sanitizeLatLngPair(
      double.tryParse((order['dropoff_lat'] ??
              order['dropoff_latitude'] ??
              order['destination_lat'] ??
              order['destination_latitude'] ??
              '')
          .toString()),
      double.tryParse((order['dropoff_lng'] ??
              order['dropoff_longitude'] ??
              order['destination_lng'] ??
              order['destination_longitude'] ??
              '')
          .toString()),
    );
    if (directDropoff != null) return directDropoff;

    final combinedText =
        '${order['items_description'] ?? ''} ${order['items_desc'] ?? ''} ${order['notes'] ?? ''} ${order['address'] ?? ''}';

    final bool isRouteOrderEarly = _hasLabeledSection(
        combinedText, const ['مكان التوصيل', 'مكان التسليم', 'موقع التسليم']);
    // في طلبات وصل لي نكتفي بأقسام التسليم الصريحة؛ الكلمات العامة (إلى/التسليم)
    // قد تلتقط وسم العنوان الذي يحمل إحداثيات أخرى.
    for (final kw in isRouteOrderEarly
        ? const ['موقع التسليم', 'مكان التسليم', 'مكان التوصيل']
        : const [
            'موقع التسليم',
            'مكان التسليم',
            'مكان التوصيل',
            'إلى:',
            'إلى',
            'التسليم',
          ]) {
      final found = _extractCoordsAfterKeyword(combinedText, kw);
      if (found != null) return found;
    }

    final addr = order['address']?.toString() ?? '';

    // طلب "وصل لي" له قسم تسليم صريح بلا إحداثيات: لا نستعمل إحداثيات الاستلام
    // الموجودة في العنوان العام؛ نرجع null ليُستخدم نص موقع التسليم في البحث.
    final bool isRouteOrder = _hasLabeledSection(
        combinedText, const ['مكان التوصيل', 'مكان التسليم', 'موقع التسليم']);
    if (isRouteOrder) {
      final latFallback = double.tryParse(
          (order['latitude'] ?? order['lat'] ?? '').toString());
      final lngFallback = double.tryParse(
          (order['longitude'] ?? order['lng'] ?? order['lon'] ?? '')
              .toString());
      return _sanitizeLatLngPair(latFallback, lngFallback);
    }

    // الطلبات العادية: إحداثيات العميل محفوظة في العنوان نفسه، وهي المرجع الأوثق.
    // (سابقاً كان يُختار آخر إحداثية في كل النص فتُؤخذ نسخة مقرّبة أو رقم عشوائي.)
    final inAddr = extractCoordinatesFromAddress(addr);
    if (inAddr != null) return inAddr;

    final allInCombined = extractAllCoordinatesFromAddress(combinedText);
    if (allInCombined.isNotEmpty) return allInCombined.first;

    final rawLat = double.tryParse(
        (order['latitude'] ?? order['lat'] ?? '').toString());
    final rawLng = double.tryParse(
        (order['longitude'] ?? order['lng'] ?? order['lon'] ?? '').toString());
    return _sanitizeLatLngPair(rawLat, rawLng);
  }

  Future<bool> launchDropoffNavigation(
    Map order, {
    bool openPinFallbackOnly = false,
  }) async {
    final coords = extractDropoffCoordinatesFromOrder(order);
    final addrText = (order['address'] ?? '').toString().trim();

    if (coords != null) {
      final lat = coords['latitude']!.toStringAsFixed(6);
      final lng = coords['longitude']!.toStringAsFixed(6);

      if (openPinFallbackOnly) {
        final candidates = <Uri>[
          Uri.parse('geo:$lat,$lng?q=$lat,$lng'),
          Uri.parse('https://www.google.com/maps/search/?api=1&query=$lat,$lng'),
        ];
        for (final uri in candidates) {
          try {
            if (await launchUrl(uri, mode: LaunchMode.externalApplication)) {
              return true;
            }
          } catch (_) {}
        }
        return false;
      }

      final navigationCandidates = <Uri>[
        Uri.parse(
          'https://www.google.com/maps/dir/?api=1&destination=$lat,$lng&travelmode=driving',
        ),
        Uri.parse(
          'https://www.google.com/maps/dir/?api=1&destination=$lat,$lng',
        ),
        Uri.parse('google.navigation:q=$lat,$lng&mode=d'),
        Uri.parse('geo:$lat,$lng?q=$lat,$lng'),
        Uri.parse('https://www.google.com/maps/search/?api=1&query=$lat,$lng'),
      ];

      for (final uri in navigationCandidates) {
        try {
          if (await launchUrl(uri, mode: LaunchMode.externalApplication)) {
            return true;
          }
        } catch (_) {}
      }
      return false;
    }

    if (addrText.isNotEmpty) {
      final cleanQuery = addrText
          .replaceAll(RegExp(r'\s*\([^)]*\)\s*'), ' ')
          .replaceAll('،', ' ')
          .trim();
      final query = cleanQuery.isNotEmpty ? cleanQuery : addrText;
      final fallbackUri = Uri.parse(
        'https://www.google.com/maps/search/?api=1&query=${Uri.encodeComponent(query)}',
      );
      try {
        return await launchUrl(fallbackUri, mode: LaunchMode.externalApplication);
      } catch (_) {
        return false;
      }
    }

    return false;
  }

  double _parseNum(dynamic val) {
    if (val == null) return 0.0;
    if (val is num) return val.toDouble();
    final cleaned = val
        .toString()
        .replaceAll('ر.ي', '')
        .replaceAll(',', '')
        .trim();
    return double.tryParse(cleaned) ?? 0.0;
  }

  bool orderHasUnpricedItems(Map order) {
    final desc =
        '${order['items_description'] ?? ''} ${order['items_desc'] ?? ''} ${order['notes'] ?? ''}';
    if (desc.contains('يحدد لاحقاً') ||
        desc.contains('يحدد لاحقا') ||
        desc.contains('يُحدد لاحقاً') ||
        desc.contains('يُحدد لاحقا') ||
        desc.contains('السعر يحدده المندوب') ||
        desc.contains('يحدده المندوب')) {
      return true;
    }

    final categoryText =
        '${order['category'] ?? ''} ${order['section'] ?? ''} ${order['service_type'] ?? ''} $desc'
            .toLowerCase();

    if (categoryText.contains('وصل لي') || categoryText.contains('وصللي')) {
      return false;
    }

    final prodPrice = getOrderProductsTotal(order);
    if (prodPrice <= 0) {
      const keywords = [
        'بقالة',
        'بقاله',
        'سوبر ماركت',
        'صيدلية',
        'صيدليه',
        'أدوية',
        'ادوية',
        'هدايا',
        'إكسسوارات',
        'اكسسوارات',
        'خضروات',
        'خضار',
        'فواكه',
        'طلب خاص',
      ];
      return keywords.any((k) => categoryText.contains(k));
    }

    return false;
  }

  double getOrderProductsTotal(Map order) {
    final deliveryFee = _parseNum(order['delivery_fee']);
    final explicitProd = _parseNum(
      order['products_total'] ??
          order['items_price'] ??
          order['products_price'],
    );
    final rawTotal = _parseNum(
      order['total_price'] ?? order['total_amount'] ?? order['total'],
    );
    final status = (order['status'] ?? '').toString().trim();

    if (explicitProd > 0) {
      // حماية من بقاء products_total قديماً بعد تسعير المندوب النهائي:
      // إذا كان الإجمالي المحفوظ أكبر من (المنتجات + التوصيل) في حالات التسعير
      // النهائي، نعتمد الفارق كسعر منتجات حتى تتطابق كل الشاشات.
      const finalPricingStatuses = {
        'finalPricingSentToCustomer',
        'final_pricing_sent_to_customer',
        'finalPricingApproved',
        'final_pricing_approved',
      };
      if (finalPricingStatuses.contains(status) &&
          rawTotal > explicitProd + deliveryFee) {
        return rawTotal - deliveryFee;
      }
      return explicitProd;
    }

    if (rawTotal > 0) {
      if (deliveryFee > 0 &&
          rawTotal > deliveryFee &&
          status != 'waitingForPricing' &&
          status != 'waiting_for_pricing') {
        return rawTotal - deliveryFee;
      }
      if (deliveryFee > 0 && rawTotal == deliveryFee) {
        return 0.0;
      }
      return rawTotal;
    }

    return 0.0;
  }

  double getOrderDeliveryFee(Map order) {
    return _parseNum(order['delivery_fee']);
  }

  double getOrderGrandTotal(Map order) {
    final prodTotal = getOrderProductsTotal(order);
    final deliveryFee = getOrderDeliveryFee(order);
    return prodTotal + deliveryFee;
  }

  Map<String, dynamic> _normalizeOrderFinancials(Map rawOrder) {
    final orderMap = Map<String, dynamic>.from(rawOrder);
    final prodTotal = getOrderProductsTotal(orderMap);
    final deliveryFee = getOrderDeliveryFee(orderMap);
    final grandTotal = prodTotal + deliveryFee;

    orderMap['products_total'] = prodTotal;
    orderMap['delivery_fee'] = deliveryFee;
    orderMap['total_price'] = grandTotal;
    orderMap['total_amount'] = grandTotal;
    return orderMap;
  }

  String? get _accessToken => supabase.auth.currentSession?.accessToken;

  bool get _hasConfiguredBackend {
    const url = ApiService.baseUrl;
    return url.isNotEmpty &&
        !url.contains('10.0.2.2') &&
        !url.contains('localhost') &&
        !url.contains('127.0.0.1');
  }

  Uri _buildBackendUri(String path) {
    final base = ApiService.baseUrl.endsWith('/')
        ? ApiService.baseUrl.substring(0, ApiService.baseUrl.length - 1)
        : ApiService.baseUrl;
    final normalizedPath = path.startsWith('/') ? path : '/$path';
    return Uri.parse('$base$normalizedPath');
  }

  Map<String, String> _backendHeaders() {
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json',
    };
    final token = _accessToken;
    if (token != null && token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    return headers;
  }

  Future<JsonMap> _postBackend(
    String path,
    JsonMap body, {
    Duration timeout = _fastNetworkTimeout,
  }) async {
    if (!_hasConfiguredBackend) {
      throw Exception('Backend غير مفعّل بعد');
    }

    final response = await _httpClient
        .post(
          _buildBackendUri(path),
          headers: _backendHeaders(),
          body: jsonEncode(body),
        )
        .timeout(timeout);

    final decoded = response.body.isNotEmpty
        ? jsonDecode(response.body)
        : <String, dynamic>{};

    if (response.statusCode >= 200 && response.statusCode < 300) {
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return {'data': decoded};
    }

    final errorMsg = decoded is Map
        ? (decoded['error'] ?? decoded['message'] ?? 'تعذر إتمام العملية')
            .toString()
        : 'تعذر إتمام العملية';
    throw Exception(errorMsg);
  }

  bool _isCourierSession(User? user) {
    if (user == null) return false;
    final roleMeta = user.appMetadata['role']?.toString() ??
        user.userMetadata?['role']?.toString() ??
        '';
    final email = (user.email ?? '').toLowerCase();
    return roleMeta == 'courier' || email.endsWith('@courier.fast.local');
  }

  Future<bool> _isCourierAccount(
    User? user, {
    String? usernameInput,
  }) async {
    if (user == null) return false;
    if (_isCourierSession(user)) return true;

    try {
      final byAuth = await supabase
          .from('couriers')
          .select('id, status')
          .eq('auth_user_id', user.id)
          .maybeSingle()
          .timeout(_authTimeout);
      if (byAuth != null && byAuth['status']?.toString() != 'disabled') {
        return true;
      }

      final email = (user.email ?? '').trim().toLowerCase();
      final emailPrefix =
          email.contains('@') ? email.split('@').first.trim() : email;
      final cleanInput = (usernameInput ?? _activeCourierUsernameHint ?? '')
          .trim()
          .toLowerCase();
      final inputPrefix = cleanInput.contains('@')
          ? cleanInput.split('@').first.trim()
          : cleanInput;

      final candidates = <String>{
        if (cleanInput.isNotEmpty) cleanInput,
        if (inputPrefix.isNotEmpty) inputPrefix,
        if (emailPrefix.isNotEmpty) emailPrefix,
      };

      for (final candidate in candidates) {
        final byUsername = await supabase
            .from('couriers')
            .select('id, status')
            .ilike('username', candidate)
            .maybeSingle()
            .timeout(_authTimeout);
        if (byUsername != null &&
            byUsername['status']?.toString() != 'disabled') {
          return true;
        }
      }
    } catch (e) {
      debugPrint('خطأ في التحقق من حساب المندوب: $e');
    }

    return false;
  }

  Future<JsonMapNullable> _verifyAdminFromBackendOrSchema(
    User? user, {
    String? loginInput,
  }) async {
    if (user == null) return null;

    if (await _isCourierAccount(user, usernameInput: loginInput)) {
      return null;
    }

    if (_hasConfiguredBackend) {
      final token = _accessToken;
      if (token != null && token.isNotEmpty) {
        try {
          final res = await _postBackend(
            '/api/auth/admin/verify',
            {},
            timeout: _authTimeout,
          );
          if (res['is_admin'] == true || res['valid'] == true) {
            return res['admin'] is Map
                ? Map<String, dynamic>.from(res['admin'] as Map)
                : <String, dynamic>{'verified': true};
          }
        } catch (_) {}
      }
    }

    try {
      final phone = _normalizePhone(user.phone ?? '');
      if (phone.isNotEmpty) {
        final formattedPhone = '+967$phone';
        final zeroPhone = '0$phone';
        final rowByPhone = await supabase
            .from('admins')
            .select('id, username, phone')
            .or('phone.eq.$phone,phone.eq.$formattedPhone,phone.eq.$zeroPhone')
            .maybeSingle()
            .timeout(_authTimeout);
        if (rowByPhone != null) {
          return Map<String, dynamic>.from(rowByPhone);
        }
      }

      final email = (user.email ?? '').trim().toLowerCase();
      final emailPrefix =
          email.contains('@') ? email.split('@').first.trim() : email;
      final cleanInput = (loginInput ?? '').trim().toLowerCase();
      final inputPrefix = cleanInput.contains('@')
          ? cleanInput.split('@').first.trim()
          : cleanInput;

      final candidates = <String>{
        if (email.isNotEmpty) email,
        if (emailPrefix.isNotEmpty) emailPrefix,
        if (cleanInput.isNotEmpty) cleanInput,
        if (inputPrefix.isNotEmpty) inputPrefix,
      };

      for (final candidate in candidates) {
        final row = await supabase
            .from('admins')
            .select('id, username, phone')
            .ilike('username', candidate)
            .maybeSingle()
            .timeout(_authTimeout);
        if (row != null) {
          return Map<String, dynamic>.from(row);
        }
      }
    } catch (e) {
      debugPrint('خطأ في التحقق من جدول admins: $e');
    }
    return null;
  }

  Future<void> _syncAdminProfileFromAuth(
    User? user, {
    JsonMap? verifiedAdminRow,
  }) async {
    if (user == null) return;
    final row = verifiedAdminRow ?? await _verifyAdminFromBackendOrSchema(user);
    if (row != null) {
      _activeAdminRowId = row['id'];
    }
    unawaited(syncFcmTokenForCurrentUsers());
  }

  Future<void> _applyAuthenticatedUserRole(
    User? user, {
    String? loginInput,
  }) async {
    if (user == null) {
      isAdminLoggedIn = false;
      currentCourier = null;
      _activeAdminRowId = null;
      return;
    }

    if (await _isCourierAccount(user, usernameInput: loginInput)) {
      isAdminLoggedIn = false;
      _activeAdminRowId = null;
      await _loadCourierSession(usernameInput: loginInput);
      return;
    }

    final adminRow = await _verifyAdminFromBackendOrSchema(
      user,
      loginInput: loginInput,
    );
    if (adminRow != null) {
      isAdminLoggedIn = true;
      currentCourier = null;
      _activeAdminRowId = adminRow['id'];
      await _syncAdminProfileFromAuth(
        user,
        verifiedAdminRow: adminRow,
      );
    } else {
      isAdminLoggedIn = false;
      _activeAdminRowId = null;
      if (currentCourier == null) {
        await _loadCourierSession(usernameInput: loginInput);
      }
    }
  }

  void _initAuthListener() {
    _authSub = supabase.auth.onAuthStateChange.listen((data) async {
      if (_isManualAuthInProgress || _isDisposed) return;
      final session = data.session;
      if (session != null) {
        await _applyAuthenticatedUserRole(
          session.user,
          loginInput: _activeCourierUsernameHint,
        );
      } else {
        isAdminLoggedIn = false;
        currentCourier = null;
        _activeAdminRowId = null;
        if (userProfile == null) {
          await _loadUserSession();
        }
      }
      _syncNotificationServiceContext();
      await _loadSavedNotificationsForCurrentRole();
      unawaited(fetchNotificationsFromSupabase());
      listenToNotificationsRealtime();
      if (isAdminLoggedIn || currentCourier != null) {
        unawaited(fetchCouriersFromSupabase());
        listenToCouriersRealtime();
      }
      unawaited(syncFcmTokenForCurrentUsers());
      _safeNotifyListeners();
    });
  }

  Future<void> _initializeApplicationState() async {
    await Future.wait([
      checkPrivacyPolicyStatus(),
      _loadFavoritesFromPrefs(),
      _loadVerifiedOtpPhoneFromPrefs(),
      _loadUserSession(),
      _checkInitialSessions(),
    ]);
    _syncNotificationServiceContext();
    unawaited(ReliablePushService.initialize());
    await _loadSavedNotificationsForCurrentRole();
    unawaited(fetchNotificationsFromSupabase());
    unawaited(syncFcmTokenForCurrentUsers());

    await Future.wait([
      fetchStoreSettings(),
      fetchRestaurantsAndCategories(),
      fetchProductsFromSupabase(),
    ]);

    if (isAdminLoggedIn || currentCourier != null) {
      await fetchCouriersFromSupabase();
      listenToCouriersRealtime();
    }

    unawaited(Future.wait([
      fetchRestaurantAverages(),
      fetchCourierAverages(),
      fetchPopularStats(),
      recordVisitorVisit(),
      fetchTotalVisitorsCount(),
      if (isAdminLoggedIn) fetchAdminFinancialReports(),
    ]));

    listenToOrdersRealtime();
    listenToMessagesRealtime();
    listenToNotificationsRealtime();
    listenToStoreSettingsRealtime();
    _startPeriodicOrdersResync();
    initializeInternetListener();
  }

  void _startPeriodicOrdersResync() {
    _ordersResyncTimer?.cancel();
    _ordersResyncTimer = Timer.periodic(const Duration(seconds: 25), (_) {
      if (_isDisposed || !isConnectedToInternet) return;
      if (isAdminLoggedIn || currentCourier != null) {
        unawaited(fetchCouriersFromSupabase());
      } else {
        unawaited(resetExpiredCouriersAttendanceIfNeeded());
      }
      unawaited(_silentRefreshOrders());
    });
    _startPeriodicMessagesResync();
  }

  void _startPeriodicMessagesResync() {
    _messagesResyncTimer?.cancel();
    _lastPolledMessageTimestamp ??=
        DateTime.now().toUtc().subtract(const Duration(seconds: 30));
    _messagesResyncTimer = Timer.periodic(const Duration(seconds: 12), (_) {
      if (_isDisposed || !isConnectedToInternet) return;
      unawaited(_pollRecentMessagesFallback());
    });
  }

  Future<void> _pollRecentMessagesFallback() async {
    if (_isPollingMessages) return;
    _isPollingMessages = true;
    try {
      final since = (_lastPolledMessageTimestamp ??
              DateTime.now().toUtc().subtract(const Duration(seconds: 30)))
          .toIso8601String();
      final rows = await supabase
          .from('messages')
          .select()
          .gt('created_at', since)
          .order('created_at', ascending: true)
          .limit(30)
          .timeout(_fastNetworkTimeout);

      for (final raw in rows) {
        final msg = Map<String, dynamic>.from(raw);
        final createdStr = msg['created_at']?.toString() ?? '';
        final parsedCreated = DateTime.tryParse(createdStr)?.toUtc();
        if (parsedCreated != null &&
            (_lastPolledMessageTimestamp == null ||
                parsedCreated.isAfter(_lastPolledMessageTimestamp!))) {
          _lastPolledMessageTimestamp = parsedCreated;
        }
        _handleIncomingChatMessage(msg, showSystemLocal: true);
      }
    } catch (_) {
    } finally {
      _isPollingMessages = false;
    }
  }

  String _ordersSignature(List<Map<String, dynamic>> list) {
    final sortedIds = list.map((o) {
      return '${o['id']}:${o['status']}:${o['delivery_fee']}:${o['products_total']}:${o['assigned_courier']}:${o['total_price'] ?? o['total'] ?? ''}';
    }).toList()
      ..sort();
    return sortedIds.join('|');
  }

  Future<void> _silentRefreshOrders() async {
    if (_isSilentRefreshingOrders) return;
    _isSilentRefreshingOrders = true;
    try {
      unawaited(fetchNotificationsFromSupabase());
      final List<Map<String, dynamic>> list;
      if (isAdminLoggedIn || currentCourier != null) {
        final data = await supabase
            .from('orders')
            .select()
            .order('created_at', ascending: false)
            .limit(150)
            .timeout(_fastNetworkTimeout);
        list = List<Map<String, dynamic>>.from(data)
            .map(_normalizeOrderFinancials)
            .toList();
      } else {
        list = await _fetchCustomerOrdersScoped();
      }
      final oldSig = _ordersSignature(orders);
      final newSig = _ordersSignature(list);
      if (oldSig != newSig) {
        orders = list;
        _sortOrders();
        unawaited(fetchPopularStats());
        if (isAdminLoggedIn) {
          unawaited(fetchAdminFinancialReports());
        }
        _safeNotifyListeners();
      }
    } catch (_) {
    } finally {
      _isSilentRefreshingOrders = false;
    }
  }

  void _syncNotificationServiceContext() {
    try {
      if (isAdminLoggedIn && currentCourier == null) {
        NotificationService.setActiveContext(
          role: 'admin',
          recipientId: (_activeAdminRowId ?? 'admin').toString().trim(),
          phone: null,
        );
        return;
      }

      if (currentCourier != null) {
        final courierId = (currentCourier?['id'] ?? '').toString().trim();
        final courierPhone =
            _normalizePhone(currentCourier?['phone']?.toString() ?? '');
        NotificationService.setActiveContext(
          role: 'courier',
          recipientId: courierId.isNotEmpty ? courierId : null,
          phone: courierPhone.isNotEmpty ? courierPhone : null,
        );
        return;
      }

      final phone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
      final customerId = (userProfile?['id'] ?? '').toString().trim();
      NotificationService.setActiveContext(
        role: 'customer',
        recipientId: customerId.isNotEmpty
            ? customerId
            : (phone.isNotEmpty ? phone : null),
        phone: phone.isNotEmpty ? phone : null,
      );
    } catch (e) {
      debugPrint('تعذر تحديث سياق NotificationService النشط: $e');
    }
  }

  Future<void> syncFcmTokenForCurrentUsers() async {
    try {
      _syncNotificationServiceContext();
      final token = await FcmPushService.getTokenSafe();
      if (token == null || token.trim().isEmpty) {
        debugPrint('FCM sync skipped: token is null/empty');
        return;
      }
      final cleanToken = token.trim();

      if (isAdminLoggedIn && currentCourier == null) {
        NotificationService.setActiveContext(
          role: 'admin',
          recipientId: (_activeAdminRowId ?? 'admin').toString().trim(),
          phone: null,
        );
        await FcmPushService.syncTokenForCurrentUser(
          role: 'admin',
          rowId: _activeAdminRowId,
          explicitToken: cleanToken,
        );
        return;
      }

      if (currentCourier != null) {
        final courierId = currentCourier!['id'];
        final courierPhone =
            _normalizePhone(currentCourier?['phone']?.toString() ?? '');
        NotificationService.setActiveContext(
          role: 'courier',
          recipientId: courierId?.toString(),
          phone: courierPhone.isNotEmpty ? courierPhone : null,
        );
        await FcmPushService.syncTokenForCurrentUser(
          role: 'courier',
          rowId: courierId,
          phone: courierPhone.isNotEmpty ? courierPhone : null,
          explicitToken: cleanToken,
        );
        return;
      }

      final phone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
      if (phone.isNotEmpty) {
        NotificationService.setActiveContext(
          role: 'customer',
          recipientId: userProfile?['id']?.toString() ?? phone,
          phone: phone,
        );
        await FcmPushService.syncTokenForCurrentUser(
          role: 'customer',
          rowId: userProfile?['id'],
          phone: phone,
          explicitToken: cleanToken,
        );
      } else {
        NotificationService.setActiveContext(
          role: 'customer',
          recipientId: null,
          phone: null,
        );
      }
    } catch (e) {
      debugPrint('تعذر مزامنة FCM Token: $e');
    }
  }

  void recordExternalPushNotification({
    required String title,
    required String body,
    String? type,
    String? orderId,
    String? chatId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? extraData,
    bool showSystemLocal = false,
  }) {
    final cleanTitle = title.trim();
    final cleanBody = body.trim();
    if (cleanTitle.isEmpty && cleanBody.isEmpty) return;

    final merged = <String, dynamic>{
      if (extraData != null) ...extraData,
      if (data != null) ...data,
    };

    final resolvedOrderId =
        (orderId ?? merged['order_id'] ?? merged['orderId'] ?? '')
            .toString()
            .trim();
    final resolvedType =
        (type ?? merged['event_type'] ?? merged['type'] ?? 'general')
            .toString()
            .trim();

    if (resolvedType == 'chat_message' && _isChatCurrentlyOpen(resolvedOrderId)) {
      return;
    }

    _addNotificationToFeed(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      title: cleanTitle,
      body: cleanBody,
      type: resolvedType,
      orderId: resolvedOrderId.isNotEmpty ? resolvedOrderId : null,
      isRead: false,
      createdAt: DateTime.now().toIso8601String(),
      showSystemLocal: showSystemLocal,
    );
  }

  Future<void> fetchPopularStats() async {
    final Map<String, int> prodCounts = {};
    final Map<String, int> stCounts = {};
    final Map<String, int> catCounts = {};

    final Map<String, ProductModel> productByLowerName = {};
    for (final p in _products) {
      final pLower = p.name.trim().toLowerCase();
      if (pLower.isNotEmpty) {
        productByLowerName[pLower] = p;
      }
    }

    void bumpProduct(ProductModel p, int qty) {
      final addQty = qty > 0 ? qty : 1;
      final pKey = p.name.trim().toLowerCase();
      if (pKey.isNotEmpty) {
        prodCounts[pKey] = (prodCounts[pKey] ?? 0) + addQty;
      }
      final sKey = p.restaurantName.trim().toLowerCase();
      if (sKey.isNotEmpty) {
        stCounts[sKey] = (stCounts[sKey] ?? 0) + addQty;
      }
      final cKey = p.category.trim().toLowerCase();
      if (cKey.isNotEmpty) {
        catCounts[cKey] = (catCounts[cKey] ?? 0) + addQty;
      }
    }

    try {
      final orderItemsRows = await supabase
          .from('order_items')
          .select('order_id, product_name, quantity')
          .limit(500)
          .timeout(_fastNetworkTimeout);

      final Set<String> ordersWithItems = {};
      for (final row in orderItemsRows) {
        final pName = (row['product_name'] ?? '').toString().trim();
        final qty = int.tryParse(row['quantity']?.toString() ?? '1') ?? 1;
        final oid = row['order_id']?.toString().trim() ?? '';
        if (oid.isNotEmpty) ordersWithItems.add(oid);

        if (pName.isNotEmpty) {
          final lowerName = pName.toLowerCase();
          prodCounts[lowerName] =
              (prodCounts[lowerName] ?? 0) + (qty > 0 ? qty : 1);

          ProductModel? matchedProduct = productByLowerName[lowerName];
          if (matchedProduct == null) {
            for (final entry in productByLowerName.entries) {
              if (lowerName.contains(entry.key) ||
                  entry.key.contains(lowerName)) {
                matchedProduct = entry.value;
                break;
              }
            }
          }
          if (matchedProduct != null) {
            bumpProduct(matchedProduct, qty);
          }
        }
      }

      for (final order in orders) {
        final status = (order['status'] ?? '').toString().trim();
        if (status == 'cancelled' || status == 'cancelledByCustomer') continue;

        final oid = order['id']?.toString().trim() ?? '';
        final restName =
            (order['restaurant_name'] ?? order['restaurantName'] ?? '')
                .toString()
                .trim();
        final restId = (order['restaurant_id'] ?? '').toString().trim();

        if (restName.isNotEmpty) {
          stCounts[restName.toLowerCase()] =
              (stCounts[restName.toLowerCase()] ?? 0) + 1;
        }
        if (restId.isNotEmpty) {
          stCounts[restId.toLowerCase()] =
              (stCounts[restId.toLowerCase()] ?? 0) + 1;
        }

        if (oid.isEmpty || !ordersWithItems.contains(oid)) {
          final desc = (order['items_desc'] ?? order['items_description'] ?? '')
              .toString()
              .toLowerCase();
          if (desc.isNotEmpty) {
            for (final entry in productByLowerName.entries) {
              if (desc.contains(entry.key)) {
                bumpProduct(entry.value, 1);
              }
            }
          }
        }
      }
    } catch (e) {
      debugPrint('خطأ في حساب إحصائيات الأكثر طلباً: $e');
    }

    productOrderCounts = prodCounts;
    storeOrderCounts = stCounts;
    categoryOrderCounts = catCounts;
    _categoryProductsCache.clear();
    _subCategoriesCache.clear();
    _safeNotifyListeners();
  }

  int getProductOrderScore(ProductModel product) {
    final nameKey = product.name.trim().toLowerCase();
    return productOrderCounts[nameKey] ?? 0;
  }

  int getStoreOrderScore(Map<String, dynamic> store) {
    final idKey = (store['id'] ?? '').toString().trim().toLowerCase();
    final nameKey = (store['name'] ?? '').toString().trim().toLowerCase();
    final displayOrder =
        int.tryParse(store['display_order']?.toString() ?? '0') ?? 0;
    final countScore =
        (storeOrderCounts[idKey] ?? 0) + (storeOrderCounts[nameKey] ?? 0);
    return countScore * 100 - displayOrder;
  }

  int getCategoryOrderScore(String categoryName) {
    final key = categoryName.trim().toLowerCase();
    if (key == 'الكل') return 999999999;
    int score = (categoryOrderCounts[key] ?? 0) * 100;
    for (final p in _products) {
      if (p.category.trim().toLowerCase() == key) {
        score += productOrderCounts[p.name.trim().toLowerCase()] ?? 0;
      }
    }
    return score;
  }

  Future<void> _checkInitialSessions() async {
    final session = supabase.auth.currentSession;
    if (session != null) {
      await _applyAuthenticatedUserRole(session.user);
    } else {
      isAdminLoggedIn = false;
      currentCourier = null;
      _activeAdminRowId = null;
    }
  }

  List<Map<String, dynamic>> restaurantsList = [];
  List<Map<String, dynamic>> categoriesList = [];
  List<Map<String, dynamic>> homeProjectsList = [];
  String? selectedCategory;

  bool isRestaurantOrder(Map order) {
    final cat = (order['category'] ??
            order['section'] ??
            order['service_type'] ??
            '')
        .toString()
        .trim()
        .toLowerCase();
    if (cat.contains('مطعم') ||
        cat.contains('مطاعم') ||
        cat.contains('restaurant') ||
        cat.contains('مشروع منزلي') ||
        cat.contains('مشاريع منزلية')) {
      return true;
    }
    if (order['is_home_project'] == true) return true;
    final restName = (order['restaurant_name'] ?? order['restaurantName'] ?? '')
        .toString()
        .trim();
    if (restName.isNotEmpty && restName != 'متجر عام') {
      return restaurantsList.any(
        (r) =>
            (r['name'] ?? '').toString().trim().toLowerCase() ==
            restName.toLowerCase(),
      );
    }
    return false;
  }

  String _extractLogoUrl(Map<String, dynamic> row) {
    const candidateKeys = [
      'logo_url',
      'image_url',
      'logo',
      'image',
      'icon_url',
      'avatar_url',
      'photo_url',
    ];
    for (final key in candidateKeys) {
      final val = row[key]?.toString().trim() ?? '';
      if (val.isNotEmpty) {
        return val;
      }
    }
    return '';
  }

  String _resolveFallbackLogoForName(String name) {
    final clean = name.trim();
    if (clean.isEmpty) return '';
    final lowerKey = clean.toLowerCase();
    if (_logoLookupCache.containsKey(lowerKey)) {
      return _logoLookupCache[lowerKey]!;
    }

    String resolved = '';
    for (final r in restaurantsList) {
      final rName = (r['name'] ?? r['title'] ?? '').toString().trim();
      if (rName.toLowerCase() == lowerKey) {
        final logo = _extractLogoUrl(r);
        if (logo.isNotEmpty) {
          resolved = logo;
          break;
        }
      }
    }
    if (resolved.isEmpty) {
      for (final hp in homeProjectsList) {
        final hpName = (hp['name'] ?? hp['title'] ?? '').toString().trim();
        if (hpName.toLowerCase() == lowerKey) {
          final logo = _extractLogoUrl(hp);
          if (logo.isNotEmpty) {
            resolved = logo;
            break;
          }
        }
      }
    }
    if (resolved.isEmpty) {
      for (final p in products) {
        if (p.restaurantName.trim().toLowerCase() == lowerKey &&
            p.imageUrl.trim().isNotEmpty) {
          resolved = p.imageUrl.trim();
          break;
        }
      }
    }

    _logoLookupCache[lowerKey] = resolved;
    return resolved;
  }

  Future<void> fetchRestaurantsAndCategories() async {
    try {
      final results = await Future.wait([
        supabase.from('restaurants').select().timeout(_fastNetworkTimeout),
        supabase.from('categories').select().timeout(_fastNetworkTimeout),
      ]);

      final restRes = results[0];
      final catRes = results[1];

      restaurantsList = List<Map<String, dynamic>>.from(restRes).map((row) {
        final rawCat = (row['category'] ?? row['type'] ?? '').toString().trim();
        final normalizedCat =
            (rawCat == 'المشاريع المنزلية' || rawCat == 'home_projects')
                ? 'مشاريع منزلية'
                : rawCat;
        final nameVal = (row['name'] ?? row['title'] ?? '').toString().trim();
        final logoVal = _extractLogoUrl(row);
        return {
          ...row,
          'name': nameVal,
          'category': normalizedCat,
          'logo_url': logoVal,
          'image_url': logoVal,
          'is_active': row['is_active'] ?? true,
        };
      }).toList();

      final fetchedCategories = List<Map<String, dynamic>>.from(catRes);
      final hasHomeProjects = fetchedCategories.any((c) {
        final n = (c['name'] ?? '').toString().trim();
        return n == 'مشاريع منزلية' || n == 'المشاريع المنزلية';
      });
      if (!hasHomeProjects) {
        fetchedCategories.add({
          'name': 'مشاريع منزلية',
        });
      }
      categoriesList = fetchedCategories;

      try {
        final hpRes = await supabase
            .from('home_projects')
            .select()
            .timeout(_fastNetworkTimeout);
        homeProjectsList = List<Map<String, dynamic>>.from(hpRes).map((row) {
          final rawCat =
              (row['category'] ?? 'مشاريع منزلية').toString().trim();
          final normalizedCat =
              (rawCat == 'المشاريع المنزلية' || rawCat == 'home_projects')
                  ? 'مشاريع منزلية'
                  : rawCat;
          final nameVal = (row['name'] ?? row['title'] ?? '').toString().trim();
          final logoVal = _extractLogoUrl(row);
          return {
            ...row,
            'name': nameVal,
            'category': normalizedCat,
            'logo_url': logoVal,
            'image_url': logoVal,
            'is_active': row['is_active'] ?? true,
          };
        }).toList();
      } catch (_) {
        homeProjectsList = restaurantsList.where((r) {
          final cat = (r['category'] ?? r['type'] ?? '').toString().trim();
          return cat == 'مشاريع منزلية' ||
              cat == 'المشاريع المنزلية' ||
              cat == 'home_projects';
        }).toList();
      }

      for (final hp in homeProjectsList) {
        final hpName = (hp['name'] ?? '').toString().trim();
        if (hpName.isEmpty) continue;
        final existingIndex = restaurantsList.indexWhere(
          (r) =>
              (r['name'] ?? '').toString().trim().toLowerCase() ==
              hpName.toLowerCase(),
        );
        if (existingIndex == -1) {
          restaurantsList.add({
            ...hp,
            'category': (hp['category'] ?? 'مشاريع منزلية').toString().trim(),
          });
        } else {
          final currentLogo = _extractLogoUrl(restaurantsList[existingIndex]);
          final hpLogo = _extractLogoUrl(hp);
          if (currentLogo.isEmpty && hpLogo.isNotEmpty) {
            restaurantsList[existingIndex]['logo_url'] = hpLogo;
            restaurantsList[existingIndex]['image_url'] = hpLogo;
          }
        }
      }

      _invalidateCatalogCaches();

      for (final r in restaurantsList) {
        if (_extractLogoUrl(r).isEmpty) {
          final name = (r['name'] ?? '').toString().trim();
          final fallbackLogo = _resolveFallbackLogoForName(name);
          if (fallbackLogo.isNotEmpty) {
            r['logo_url'] = fallbackLogo;
            r['image_url'] = fallbackLogo;
          }
        }
      }

      for (final hp in homeProjectsList) {
        if (_extractLogoUrl(hp).isEmpty) {
          final name = (hp['name'] ?? '').toString().trim();
          final fallbackLogo = _resolveFallbackLogoForName(name);
          if (fallbackLogo.isNotEmpty) {
            hp['logo_url'] = fallbackLogo;
            hp['image_url'] = fallbackLogo;
          }
        }
      }

      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في جلب المطاعم والأقسام: $e');
    }
  }

  List<String> getSubCategoriesForStore(String storeName, {String? category}) {
    final targetStore = storeName.trim().toLowerCase();
    final targetCat = (category ?? '').trim().toLowerCase();
    final cacheKey = '$targetStore|$targetCat';
    final cached = _subCategoriesCache[cacheKey];
    if (cached != null) return cached;

    final Map<String, int> subScores = {};

    for (final p in _products) {
      if (p.restaurantName.trim().toLowerCase() != targetStore) continue;
      if (targetCat.isNotEmpty &&
          targetCat != 'الكل' &&
          p.category.trim().toLowerCase() != targetCat) {
        continue;
      }
      final sub = p.subCategory.trim();
      if (sub.isNotEmpty) {
        final pScore = productOrderCounts[p.name.trim().toLowerCase()] ?? 0;
        subScores[sub] = (subScores[sub] ?? 0) + pScore;
      }
    }

    final sections = subScores.keys.toList();
    sections.sort((a, b) => (subScores[b] ?? 0).compareTo(subScores[a] ?? 0));
    final unmodifiable = List<String>.unmodifiable(sections);
    _subCategoriesCache[cacheKey] = unmodifiable;
    return unmodifiable;
  }

  List<ProductModel> getProductsByCategoryOrRestaurant(String? query) {
    final cacheKey = (query ?? '').trim().toLowerCase();
    final cached = _categoryProductsCache[cacheKey];
    if (cached != null) return cached;

    final List<ProductModel> base;
    if (query == null || query.isEmpty || query == 'الكل') {
      base = List<ProductModel>.from(_products);
    } else {
      base = _products.where((p) {
        return p.category.trim().toLowerCase() == cacheKey ||
            p.restaurantName.trim().toLowerCase() == cacheKey;
      }).toList();
    }
    base.sort(
        (a, b) => getProductOrderScore(b).compareTo(getProductOrderScore(a)));
    final unmodifiable = List<ProductModel>.unmodifiable(base);
    _categoryProductsCache[cacheKey] = unmodifiable;
    return unmodifiable;
  }

  void setSelectedCategory(String? categoryName) {
    if (selectedCategory == categoryName) return;
    selectedCategory = categoryName;
    _safeNotifyListeners();
  }

  Future<void> fetchOrders() async {
    try {
      final token = _accessToken;
      if (_hasConfiguredBackend &&
          isAdminLoggedIn &&
          token != null &&
          token.isNotEmpty) {
        try {
          final backendOrders = await ApiService.fetchAdminOrders(token)
              .timeout(_fastNetworkTimeout);
          orders = List<Map<String, dynamic>>.from(backendOrders)
              .map(_normalizeOrderFinancials)
              .toList();
        } catch (_) {
          final initialData = await supabase
              .from('orders')
              .select()
              .order('created_at', ascending: false)
              .limit(150)
              .timeout(_fastNetworkTimeout);
          orders = List<Map<String, dynamic>>.from(initialData)
              .map(_normalizeOrderFinancials)
              .toList();
        }
      } else if (isAdminLoggedIn || currentCourier != null) {
        final initialData = await supabase
            .from('orders')
            .select()
            .order('created_at', ascending: false)
            .limit(150)
            .timeout(_fastNetworkTimeout);
        orders = List<Map<String, dynamic>>.from(initialData)
            .map(_normalizeOrderFinancials)
            .toList();
      } else {
        orders = await _fetchCustomerOrdersScoped();
      }
      _sortOrders();
      unawaited(fetchPopularStats());
      if (isAdminLoggedIn) {
        unawaited(fetchAdminFinancialReports());
      }
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في جلب الطلبات: $e');
    }
  }

  bool hasAcceptedPrivacyPolicy = false;

  Future<void> checkPrivacyPolicyStatus() async {
    try {
      final prefs = await _getPrefs();
      hasAcceptedPrivacyPolicy = prefs.getBool('privacy_accepted') ?? false;
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في قراءة حالة سياسة الخصوصية: $e');
    }
  }

  Future<void> setPrivacyPolicyAccepted(bool accepted) async {
    try {
      final prefs = await _getPrefs();
      await prefs.setBool('privacy_accepted', accepted);
      hasAcceptedPrivacyPolicy = accepted;
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في حفظ حالة سياسة الخصوصية: $e');
    }
  }

  bool isConnectedToInternet = true;
  final Connectivity _connectivity = Connectivity();

  void initializeInternetListener() {
    if (_connectivitySub != null) unawaited(_connectivitySub!.cancel());
    _connectivity.checkConnectivity().then((result) {
      if (!_isDisposed) _updateConnectionStatus(result);
    });

    _connectivitySub = _connectivity.onConnectivityChanged.listen((results) {
      if (!_isDisposed) _updateConnectionStatus(results);
    });
  }

  void _updateConnectionStatus(List<ConnectivityResult> results) {
    final previousState = isConnectedToInternet;
    isConnectedToInternet = results.isNotEmpty &&
        !results.contains(ConnectivityResult.none);

    if (previousState && !isConnectedToInternet) {
      addLocalNotification(
        'تم انقطاع الإنترنت',
        'تحقق من اتصالك بالشبكة لإتمام الطلبات وتحديث البيانات.',
        type: 'network_alert',
        persistToDb: false,
      );
    } else if (!previousState && isConnectedToInternet) {
      addLocalNotification(
        'عودة الاتصال بالإنترنت',
        'تم استعادة الاتصال بالشبكة بنجاح.',
        type: 'network_success',
        persistToDb: false,
      );
      unawaited(syncFcmTokenForCurrentUsers());
      unawaited(fetchNotificationsFromSupabase());
      unawaited(_silentRefreshOrders());
      unawaited(_pollRecentMessagesFallback());
      listenToOrdersRealtime();
      listenToMessagesRealtime();
      listenToNotificationsRealtime();
      if (isAdminLoggedIn || currentCourier != null) {
        unawaited(fetchCouriersFromSupabase());
      }
      unawaited(fetchRestaurantsAndCategories());
      unawaited(fetchProductsFromSupabase());
      unawaited(fetchRestaurantAverages());
      unawaited(fetchCourierAverages());
      unawaited(fetchPopularStats());
    }

    _safeNotifyListeners();
  }

  int totalVisitorsCount = 0;

  Future<void> recordVisitorVisit() async {
    try {
      await supabase
          .from('visitor_logs')
          .insert({
            'visitor_identifier': userProfile?['phone'] ??
                'guest_${DateTime.now().millisecondsSinceEpoch}',
          })
          .timeout(_fastNetworkTimeout);
    } catch (e) {
      debugPrint('خطأ في تسجيل الزيارة: $e');
    }
  }

  Future<void> fetchTotalVisitorsCount() async {
    try {
      // عدّ على الخادم بدل تحميل كل الصفوف (كان يتوقف عند 1000 صف فيُظهر رقماً خاطئاً).
      final int visitorsTotal = await supabase
          .from('visitor_logs')
          .count(CountOption.exact)
          .timeout(_fastNetworkTimeout);
      totalVisitorsCount = visitorsTotal;
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في جلب عدد الزوار: $e');
    }
  }

  double totalRevenue = 0.0;
  double totalDeliveryFeesRevenue = 0.0;
  double totalGrandRevenue = 0.0;
  double todayRevenue = 0.0;
  double unsettledCourierFees = 0.0;
  int todayOrdersCount = 0;
  int completedOrdersCount = 0;
  int pendingOrdersCount = 0;
  int cancelledOrdersCount = 0;

  double _extractOrderProductsTotal(Map order) {
    return getOrderProductsTotal(order);
  }

  Future<void> fetchAdminFinancialReports() async {
    if (!isAdminLoggedIn) return;
    try {
      // Supabase يُرجع 1000 صف كحد أقصى في الطلب الواحد؛ كان التقرير يحسب أول
      // 1000 طلب فقط فتصبح الإيرادات ناقصة بصمت. نجلب على دفعات حتى النهاية.
      final List<Map<String, dynamic>> response = [];
      const int reportPageSize = 1000;
      for (var from = 0; from < 500000; from += reportPageSize) {
        final page = await supabase
            .from('orders')
            .select(
              'status, products_total, total_price, total_amount, delivery_fee, is_settled, created_at',
            )
            .order('id', ascending: true)
            .range(from, from + reportPageSize - 1)
            .timeout(_fastNetworkTimeout);
        response.addAll(List<Map<String, dynamic>>.from(page));
        if (page.length < reportPageSize) break;
      }

      var revenue = 0.0;
      var deliveryRevenue = 0.0;
      var todayRev = 0.0;
      var unsettledFees = 0.0;
      var todayCount = 0;
      var completed = 0;
      var pending = 0;
      var cancelled = 0;

      final adenNow = DateTime.now().toUtc().add(const Duration(hours: 3));

      for (final order in response) {
        final status = order['status']?.toString().trim();
        final price = _extractOrderProductsTotal(order);
        final fee = getOrderDeliveryFee(order);
        final isSettled = order['is_settled'] == true;

        final createdRaw = order['created_at']?.toString() ?? '';
        final createdUtc = DateTime.tryParse(createdRaw);
        final isToday = createdUtc != null &&
            (() {
              final createdAden =
                  createdUtc.toUtc().add(const Duration(hours: 3));
              return createdAden.year == adenNow.year &&
                  createdAden.month == adenNow.month &&
                  createdAden.day == adenNow.day;
            })();

        if (isToday &&
            status != 'cancelled' &&
            status != 'cancelledByCustomer') {
          todayCount++;
        }

        if (status == 'delivered') {
          revenue += price;
          deliveryRevenue += fee;
          completed++;
          if (isToday) {
            todayRev += (price + fee);
          }
          if (!isSettled) {
            unsettledFees += fee;
          }
        } else if (status == 'cancelled' || status == 'cancelledByCustomer') {
          cancelled++;
        } else {
          pending++;
        }
      }

      totalRevenue = revenue;
      totalDeliveryFeesRevenue = deliveryRevenue;
      totalGrandRevenue = revenue + deliveryRevenue;
      todayRevenue = todayRev;
      todayOrdersCount = todayCount;
      unsettledCourierFees = unsettledFees;
      completedOrdersCount = completed;
      pendingOrdersCount = pending;
      cancelledOrdersCount = cancelled;

      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في جلب تقارير المبيعات: $e');
    }
  }

  String? activeCouponCode;
  double couponDiscountAmount = 0.0;

  Future<String> applyCouponCode(String code, double cartSubtotal) async {
    final cleanCode = code.trim();
    if (cleanCode.isEmpty) {
      return 'الرجاء إدخال رمز الكوبون';
    }

    if (!RegExp(r'^[a-zA-Z0-9_-]{2,32}$').hasMatch(cleanCode)) {
      return 'رمز الكوبون غير صالح';
    }

    if (_hasConfiguredBackend) {
      try {
        final response = await ApiService.validateCoupon(
          cleanCode,
          cartSubtotal,
          explicitToken: _accessToken,
        ).timeout(_fastNetworkTimeout);

        couponDiscountAmount =
            double.tryParse(response['discount_amount'].toString()) ?? 0.0;
        activeCouponCode = response['code']?.toString() ?? cleanCode;

        _safeNotifyListeners();
        return response['message']?.toString() ?? 'تم تطبيق الكوبون بنجاح';
      } catch (_) {}
    }

    try {
      final escapedCode = cleanCode
          .replaceAll(r'\', r'\\')
          .replaceAll('%', r'\%')
          .replaceAll('_', r'\_');

      final coupon = await supabase
          .from('coupons')
          .select()
          .ilike('code', escapedCode)
          .eq('is_active', true)
          .maybeSingle()
          .timeout(_fastNetworkTimeout);

      if (coupon == null) {
        return 'رمز الكوبون غير صالح أو منتهي الصلاحية';
      }

      final usageLimit =
          int.tryParse(coupon['usage_limit']?.toString() ?? '') ?? 0;
      final usedCount =
          int.tryParse(coupon['used_count']?.toString() ?? '0') ?? 0;
      if (usageLimit > 0 && usedCount >= usageLimit) {
        return 'عذراً، تم استنفاد الحد الأقصى لاستخدام هذا الكوبون';
      }

      final minOrder =
          double.tryParse(coupon['min_order_amount']?.toString() ?? '0') ?? 0.0;
      if (cartSubtotal < minOrder) {
        return 'الحد الأدنى للطلب لاستخدام هذا الكوبون هو $minOrder ر.ي';
      }

      final expiresAtStr = coupon['expires_at']?.toString();
      if (expiresAtStr != null && expiresAtStr.isNotEmpty) {
        final expiresAt = DateTime.tryParse(expiresAtStr);
        if (expiresAt != null && DateTime.now().isAfter(expiresAt)) {
          return 'انتهت صلاحية هذا الكوبون';
        }
      }

      final discountType = coupon['discount_type']?.toString() ?? 'percentage';
      final discountVal =
          double.tryParse(coupon['discount_value']?.toString() ?? '0') ?? 0.0;
      final maxDiscount =
          double.tryParse(coupon['max_discount']?.toString() ?? '0') ?? 0.0;

      var discount = discountType == 'fixed'
          ? discountVal
          : (cartSubtotal * discountVal / 100.0);

      if (maxDiscount > 0 && discount > maxDiscount) {
        discount = maxDiscount;
      }
      if (discount > cartSubtotal) {
        discount = cartSubtotal;
      }

      couponDiscountAmount = discount;
      activeCouponCode = coupon['code']?.toString() ?? cleanCode;
      _safeNotifyListeners();
      return 'تم تطبيق الكوبون بنجاح (خصم $discount ر.ي)';
    } catch (e) {
      return 'تعذر التحقق من الكوبون: $e';
    }
  }

  void removeCoupon() {
    activeCouponCode = null;
    couponDiscountAmount = 0.0;
    _safeNotifyListeners();
  }

  List<Map<String, dynamic>> productModifiers = [];
  Map<String, Map<String, dynamic>> restaurantRatingsCache = {};

  List<String> _buildEntityLookupKeys({String? id, String? name}) {
    final keys = <String>[];
    void addNormalized(String? raw) {
      final clean = (raw ?? '').trim();
      if (clean.isNotEmpty) {
        keys.add(clean);
        final lower = clean.toLowerCase();
        if (lower != clean) keys.add(lower);
      }
    }

    addNormalized(id);
    addNormalized(name);
    return keys;
  }

  Future<void> fetchRestaurantAverages() async {
    try {
      final response = await supabase
          .from('ratings_and_reviews')
          .select('target_id, rating')
          .eq('target_type', 'restaurant')
          .timeout(_fastNetworkTimeout);

      restaurantRatingsCache.clear();
      final Map<String, List<double>> tempRatings = {};

      for (final row in response) {
        final targetId = row['target_id']?.toString().trim() ?? '';
        final rating =
            double.tryParse(row['rating']?.toString() ?? '0.0') ?? 0.0;
        if (targetId.isNotEmpty && rating > 0) {
          tempRatings.putIfAbsent(targetId, () => []).add(rating);
          tempRatings.putIfAbsent(targetId.toLowerCase(), () => []).add(rating);
        }
      }

      tempRatings.forEach((key, ratings) {
        final sum = ratings.fold(0.0, (a, b) => a + b);
        final avg = sum / ratings.length;
        restaurantRatingsCache[key] = {
          'avg': avg,
          'total': ratings.length,
        };
      });

      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في جلب تقييمات المطاعم: $e');
    }
  }

  Map<String, dynamic>? getRestaurantRatingInfo({
    String? restaurantId,
    String? restaurantName,
  }) {
    for (final key in _buildEntityLookupKeys(
      id: restaurantId,
      name: restaurantName,
    )) {
      if (restaurantRatingsCache.containsKey(key)) {
        return restaurantRatingsCache[key];
      }
    }
    return null;
  }

  Future<void> fetchCourierAverages() async {
    try {
      final response = await supabase
          .from('ratings_and_reviews')
          .select(
              'order_id, target_id, rating, comment, customer_phone, created_at')
          .eq('target_type', 'courier')
          .order('created_at', ascending: false)
          .timeout(_fastNetworkTimeout);

      courierRatingsCache.clear();
      courierReviewsCache.clear();
      ratedCourierOrderIds.clear();
      ratedCourierOrderStars.clear();

      final currentCustomerPhone =
          _normalizePhone(userProfile?['phone']?.toString() ?? '');
      final Map<String, List<double>> tempRatings = {};
      final Map<String, List<Map<String, dynamic>>> tempReviews = {};

      for (final row in response) {
        final rowMap = Map<String, dynamic>.from(row);
        final rawOrderId = rowMap['order_id'];
        final intOrderId = rawOrderId is int
            ? rawOrderId
            : int.tryParse(rawOrderId?.toString() ?? '');
        final ratingVal =
            double.tryParse(rowMap['rating']?.toString() ?? '0.0') ?? 0.0;
        final rowPhone =
            _normalizePhone(rowMap['customer_phone']?.toString() ?? '');

        if (intOrderId != null && ratingVal > 0) {
          final isCurrentCustomer = currentCustomerPhone.isEmpty ||
              rowPhone.isEmpty ||
              rowPhone == currentCustomerPhone;
          if (isCurrentCustomer) {
            ratedCourierOrderIds.add(intOrderId);
            ratedCourierOrderStars[intOrderId] = ratingVal.round().clamp(1, 5);
          }
        }

        final rawTarget = (rowMap['target_id'] ?? '').toString().trim();
        final aliasKeys = <String>{
          if (rawTarget.isNotEmpty) rawTarget,
          if (rawTarget.isNotEmpty) rawTarget.toLowerCase(),
        };

        if (rawTarget.isNotEmpty) {
          for (final c in couriers) {
            final cId = (c['id'] ?? '').toString().trim();
            final cName = (c['name'] ?? '').toString().trim();
            if ((cId.isNotEmpty && cId.toLowerCase() == rawTarget.toLowerCase()) ||
                (cName.isNotEmpty &&
                    cName.toLowerCase() == rawTarget.toLowerCase())) {
              if (cId.isNotEmpty) {
                aliasKeys.add(cId);
                aliasKeys.add(cId.toLowerCase());
              }
              if (cName.isNotEmpty) {
                aliasKeys.add(cName);
                aliasKeys.add(cName.toLowerCase());
              }
            }
          }
        }

        if (ratingVal > 0) {
          for (final key in aliasKeys) {
            tempRatings.putIfAbsent(key, () => []).add(ratingVal);
          }
        }

        for (final key in aliasKeys) {
          final list = tempReviews.putIfAbsent(key, () => []);
          final exists = list.any((existing) {
            final eOrder = existing['order_id']?.toString() ?? '';
            final nOrder = rowMap['order_id']?.toString() ?? '';
            final eComment = (existing['comment'] ?? '').toString().trim();
            final nComment = (rowMap['comment'] ?? '').toString().trim();
            final eRating = existing['rating']?.toString() ?? '';
            final nRating = rowMap['rating']?.toString() ?? '';
            return eOrder == nOrder &&
                eComment == nComment &&
                eRating == nRating;
          });
          if (!exists) {
            list.add(rowMap);
          }
        }
      }

      tempRatings.forEach((key, ratings) {
        final sum = ratings.fold(0.0, (a, b) => a + b);
        final avg = sum / ratings.length;
        courierRatingsCache[key] = {
          'avg': avg,
          'total': ratings.length,
        };
      });

      courierReviewsCache = tempReviews;
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في جلب تقييمات المناديب: $e');
    }
  }

  Map<String, dynamic>? getCourierRatingInfo({
    String? courierId,
    String? courierName,
  }) {
    for (final key in _buildEntityLookupKeys(
      id: courierId,
      name: courierName,
    )) {
      if (courierRatingsCache.containsKey(key)) {
        return courierRatingsCache[key];
      }
    }
    return null;
  }

  List<Map<String, dynamic>> getCourierReviewsList({
    String? courierId,
    String? courierName,
  }) {
    for (final key in _buildEntityLookupKeys(
      id: courierId,
      name: courierName,
    )) {
      final reviews = courierReviewsCache[key];
      if (reviews != null && reviews.isNotEmpty) {
        return List<Map<String, dynamic>>.from(reviews);
      }
    }
    return const <Map<String, dynamic>>[];
  }

  Future<void> fetchProductModifiers(String productId) async {
    try {
      final response = await supabase
          .from('product_modifiers')
          .select()
          .eq('product_id', productId)
          .timeout(_fastNetworkTimeout);

      productModifiers = List<Map<String, dynamic>>.from(response);
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في جلب إضافات المنتج: $e');
    }
  }

  Future<JsonMapNullable> fetchRestaurantRatingForOrder(dynamic orderId) async {
    try {
      final intOrderId = int.tryParse(orderId.toString());
      if (intOrderId == null) return null;

      final response = await supabase
          .from('ratings_and_reviews')
          .select('rating, comment, target_id, created_at')
          .eq('order_id', intOrderId)
          .eq('target_type', 'restaurant')
          .order('created_at', ascending: false)
          .limit(1)
          .maybeSingle()
          .timeout(_fastNetworkTimeout);

      if (response != null && response['rating'] != null) {
        return {
          'restaurant_rating': response['rating'],
          'restaurant_review': response['comment'] ?? '',
          'target_id': response['target_id'],
        };
      }
    } catch (e) {
      debugPrint('خطأ في جلب تقييم المطعم للطلب: $e');
    }
    return null;
  }

  String? get latestNotificationMessage {
    final unread = notifications.where((n) => n['is_read'] != true).toList();
    if (unread.isNotEmpty) {
      final body = unread.first['body']?.toString().trim() ?? '';
      if (body.isNotEmpty) return body;
      return unread.first['title']?.toString().trim();
    }
    return null;
  }

  final List<String> _favoriteProductIds = [];
  List<String> get favoriteProductIds => List.unmodifiable(_favoriteProductIds);

  Future<void> _loadFavoritesFromPrefs() async {
    try {
      final prefs = await _getPrefs();
      final saved = prefs.getStringList(_favoritesStorageKey);
      if (saved != null) {
        _favoriteProductIds
          ..clear()
          ..addAll(saved.where((id) => id.trim().isNotEmpty));
        _safeNotifyListeners();
      }
    } catch (e) {
      debugPrint('تعذر تحميل المفضلة: $e');
    }
  }

  Future<void> _persistFavoritesToPrefs() async {
    try {
      final prefs = await _getPrefs();
      await prefs.setStringList(_favoritesStorageKey, _favoriteProductIds);
    } catch (e) {
      debugPrint('تعذر حفظ المفضلة: $e');
    }
  }

  bool isProductFavorite(String productId) {
    return _favoriteProductIds.contains(productId);
  }

  void toggleFavorite(String productId) {
    if (_favoriteProductIds.contains(productId)) {
      _favoriteProductIds.remove(productId);
    } else {
      _favoriteProductIds.add(productId);
    }
    unawaited(_persistFavoritesToPrefs());
    _safeNotifyListeners();
  }

  List<ProductModel> get favoriteProducts {
    return products.where((p) => _favoriteProductIds.contains(p.id)).toList();
  }

  final List<AddressModel> _userAddresses = [];
  List<AddressModel> get userAddresses => List.unmodifiable(_userAddresses);

  void addOrUpdateAddress(String formattedAddress) {
    final cleanAddress = formattedAddress.trim();
    if (cleanAddress.isEmpty) {
      throw Exception('الرجاء إدخال عنوان صحيح.');
    }

    if (_userProfileData == null) {
      final activePhone = _normalizePhone(_verifiedOtpPhone ?? '');
      if (!isValidCustomerPhone(activePhone)) {
        throw Exception(
          'يرجى تسجيل الدخول وتأكيد رقم الجوال عبر OTP قبل إضافة أو تعديل العنوان.',
        );
      }
      _userProfileData = {
        'phone': activePhone,
        'name': '',
        'address': cleanAddress,
        'city': currentCity,
      };
    } else {
      _userProfileData!['address'] = cleanAddress;
      _userProfileData!['city'] = currentCity;
    }

    unawaited(_persistUserSessionToPrefs(_userProfileData!));
    final phoneStr = _normalizePhone(_userProfileData!['phone']?.toString() ?? '');
    if (isValidCustomerPhone(phoneStr)) {
      unawaited(() async {
        try {
          await supabase
              .from('customers')
              .upsert({
                'phone': phoneStr,
                'name': (_userProfileData!['name'] ?? '').toString(),
                'address': cleanAddress,
              }, onConflict: 'phone')
              .timeout(_authTimeout);
        } catch (_) {}
      }());
    }
    _safeNotifyListeners(immediate: true);
  }

  Future<void> fetchUserAddressesFromSupabase() async {
    final phoneStr = userProfile?['phone']?.toString() ?? '';
    if (phoneStr.isEmpty) {
      await _loadUserAddressesFromPrefs();
      return;
    }

    try {
      final cleanPhone = _normalizePhone(phoneStr);
      final response = await supabase
          .from('customer_addresses')
          .select()
          .eq('customer_phone', cleanPhone)
          .timeout(_fastNetworkTimeout);

      _userAddresses.clear();
      for (final row in response) {
        _userAddresses.add(AddressModel(
          id: row['id'].toString(),
          title: row['title']?.toString() ?? 'عنوان',
          area: row['area']?.toString() ?? '',
          details: row['details']?.toString() ?? '',
          instructions: row['instructions']?.toString() ?? '',
        ));
      }
      await _saveUserAddressesFromPrefs();
      _safeNotifyListeners();
    } catch (e) {
      await _loadUserAddressesFromPrefs();
    }
  }

  Future<void> addUserAddress(AddressModel address) async {
    if (address.area.trim().isEmpty && address.details.trim().isEmpty) {
      throw Exception('يرجى إدخال تفاصيل العنوان.');
    }

    _userAddresses.add(address);
    if (_userAddresses.length == 1) {
      selectDefaultAddress(address);
    } else {
      unawaited(_saveUserAddressesFromPrefs());
      _safeNotifyListeners(immediate: true);
    }

    final phoneStr = _normalizePhone(userProfile?['phone']?.toString() ?? '');
    if (isValidCustomerPhone(phoneStr)) {
      try {
        await supabase
            .from('customer_addresses')
            .insert({
              'customer_phone': phoneStr,
              'title': address.title.trim(),
              'area': address.area.trim(),
              'details': address.details.trim(),
              'instructions': address.instructions.trim(),
            })
            .timeout(_fastNetworkTimeout);
        unawaited(fetchUserAddressesFromSupabase());
      } catch (e) {
        debugPrint('خطأ في حفظ العنوان: $e');
      }
    }
  }

  Future<void> removeUserAddress(String id) async {
    _userAddresses.removeWhere((a) => a.id == id);
    unawaited(_saveUserAddressesFromPrefs());
    _safeNotifyListeners(immediate: true);

    try {
      final intId = int.tryParse(id);
      if (intId != null) {
        await supabase
            .from('customer_addresses')
            .delete()
            .eq('id', intId)
            .timeout(_fastNetworkTimeout);
      } else {
        await supabase
            .from('customer_addresses')
            .delete()
            .eq('id', id)
            .timeout(_fastNetworkTimeout);
      }
    } catch (e) {
      debugPrint('خطأ في حذف العنوان: $e');
    }
  }

  void selectDefaultAddress(AddressModel address) {
    var formattedAddress =
        '${address.title}: ${address.area} - ${address.details}';
    if (address.instructions.isNotEmpty) {
      formattedAddress += ' (تعليمات: ${address.instructions})';
    }
    addOrUpdateAddress(formattedAddress);
  }

  Future<void> _loadUserAddressesFromPrefs() async {
    try {
      final prefs = await _getPrefs();
      final addressesJson = prefs.getString('user_saved_addresses_json');
      if (addressesJson != null && addressesJson.isNotEmpty) {
        final List<dynamic> decodedList = jsonDecode(addressesJson);
        _userAddresses.clear();
        for (final item in decodedList) {
          if (item is Map) {
            _userAddresses.add(AddressModel(
              id: item['id']?.toString() ??
                  DateTime.now().millisecondsSinceEpoch.toString(),
              title: item['title']?.toString() ?? '',
              area: item['area']?.toString() ?? '',
              details: item['details']?.toString() ?? '',
              instructions: item['instructions']?.toString() ?? '',
            ));
          }
        }
        _safeNotifyListeners();
      }
    } catch (e) {
      debugPrint('خطأ في تحميل العناوين: $e');
    }
  }

  Future<void> _saveUserAddressesFromPrefs() async {
    try {
      final prefs = await _getPrefs();
      final encodedItems = _userAddresses.map((a) {
        return {
          'id': a.id,
          'title': a.title,
          'area': a.area,
          'details': a.details,
          'instructions': a.instructions,
        };
      }).toList();
      await prefs.setString(
        'user_saved_addresses_json',
        jsonEncode(encodedItems),
      );
    } catch (e) {
      debugPrint('خطأ في حفظ العناوين: $e');
    }
  }

  Future<String> _resolveCustomerPhoneForRating(int orderId) async {
    var phone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
    if (phone.isEmpty) {
      final prefs = await _getPrefs();
      phone = _normalizePhone(prefs.getString('userPhone') ?? '');
    }
    if (phone.isEmpty) {
      final orderIndex =
          orders.indexWhere((o) => o['id'].toString() == orderId.toString());
      if (orderIndex != -1) {
        phone = _normalizePhone(orders[orderIndex]['phone']?.toString() ?? '');
      }
    }
    return phone.isNotEmpty ? phone : 'guest';
  }

  Future<void> submitCourierRating({
    required String orderId,
    required String courierName,
    required double rating,
    required String reviewText,
  }) async {
    try {
      final intOrderId = int.tryParse(orderId.trim());
      if (intOrderId == null) {
        throw Exception('رقم الطلب غير صالح.');
      }
      final customerPhone = await _resolveCustomerPhoneForRating(intOrderId);

      var targetId = courierName.trim();
      final orderIndex = orders
          .indexWhere((o) => o['id'].toString() == intOrderId.toString());
      if (orderIndex != -1 &&
          orders[orderIndex]['courier_id'] != null &&
          orders[orderIndex]['courier_id'].toString().trim().isNotEmpty) {
        targetId = orders[orderIndex]['courier_id'].toString().trim();
      }
      if (targetId.isEmpty) {
        targetId = 'courier';
      }

      final existing = await supabase
          .from('ratings_and_reviews')
          .select('id')
          .eq('order_id', intOrderId)
          .eq('target_type', 'courier')
          .eq('customer_phone', customerPhone)
          .maybeSingle()
          .timeout(_fastNetworkTimeout);

      final cleanReview = reviewText.trim();
      final payload = <String, dynamic>{
        'order_id': intOrderId,
        'target_type': 'courier',
        'target_id': targetId,
        'rating': rating,
        'comment': cleanReview,
        'customer_phone': customerPhone,
      };

      if (existing != null && existing['id'] != null) {
        await supabase
            .from('ratings_and_reviews')
            .update(payload)
            .eq('id', existing['id'])
            .timeout(_fastNetworkTimeout);
      } else {
        await supabase
            .from('ratings_and_reviews')
            .insert(payload)
            .timeout(_fastNetworkTimeout);
      }

      ratedCourierOrderIds.add(intOrderId);
      ratedCourierOrderStars[intOrderId] = rating.round().clamp(1, 5);
      await fetchCourierAverages();
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في تقييم المندوب: $e');
      throw Exception(e.toString().replaceAll('Exception: ', ''));
    }
  }

  Future<void> submitRestaurantRating({
    required String orderId,
    required double rating,
    required String reviewText,
    String? restaurantName,
  }) async {
    try {
      final intOrderId = int.tryParse(orderId.trim());
      if (intOrderId == null) {
        throw Exception('رقم الطلب غير صالح.');
      }
      final customerPhone = await _resolveCustomerPhoneForRating(intOrderId);

      var targetId = (restaurantName ?? '').trim();
      final orderIndex = orders
          .indexWhere((o) => o['id'].toString() == intOrderId.toString());
      if (orderIndex != -1) {
        final restId =
            orders[orderIndex]['restaurant_id']?.toString().trim() ?? '';
        final restName =
            orders[orderIndex]['restaurant_name']?.toString().trim() ?? '';
        if (restId.isNotEmpty) {
          targetId = restId;
        } else if (targetId.isEmpty && restName.isNotEmpty) {
          targetId = restName;
        }
      }
      if (targetId.isEmpty) {
        targetId = 'restaurant';
      }

      final existing = await supabase
          .from('ratings_and_reviews')
          .select('id')
          .eq('order_id', intOrderId)
          .eq('target_type', 'restaurant')
          .eq('customer_phone', customerPhone)
          .maybeSingle()
          .timeout(_fastNetworkTimeout);

      final cleanReview = reviewText.trim();
      final payload = <String, dynamic>{
        'order_id': intOrderId,
        'target_type': 'restaurant',
        'target_id': targetId,
        'rating': rating,
        'comment': cleanReview,
        'customer_phone': customerPhone,
      };

      if (existing != null && existing['id'] != null) {
        await supabase
            .from('ratings_and_reviews')
            .update(payload)
            .eq('id', existing['id'])
            .timeout(_fastNetworkTimeout);
      } else {
        await supabase
            .from('ratings_and_reviews')
            .insert(payload)
            .timeout(_fastNetworkTimeout);
      }

      unawaited(fetchRestaurantAverages());
      _safeNotifyListeners();

      final starsText = '${rating.toStringAsFixed(1)} ⭐';
      final reviewSnippet =
          cleanReview.isNotEmpty ? ' • ملاحظة: "$cleanReview"' : '';
      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'admin',
        recipientId: 'all',
        title: 'تقييم جديد للطلب #$intOrderId $starsText',
        body: 'الجهة: $targetId • التقييم: $starsText$reviewSnippet.',
        eventType: 'restaurant_rating',
        orderId: intOrderId,
      ));
    } catch (e) {
      debugPrint('خطأ في تقييم المطعم: $e');
      throw Exception(e.toString().replaceAll('Exception: ', ''));
    }
  }

  String getArabicStatus(String? status) {
    switch (status?.trim()) {
      case 'waitingForPricing':
      case 'waiting_for_pricing':
        return 'بانتظار تحديد السعر من الإدارة';
      case 'pricingSentToCustomer':
      case 'pricing_sent_to_customer':
        return 'تم تحديد رسوم التوصيل، بانتظار موافقتك';
      case 'finalPricingSentToCustomer':
      case 'final_pricing_sent_to_customer':
        return 'تم تحديد سعر المنتجات والتوصيل، بانتظار موافقتك';
      case 'approvedByCustomer':
      case 'waitingCourierApproval':
      case 'waiting_courier_approval':
        return 'بانتظار موافقة المندوب';
      case 'acceptedByCourier':
      case 'accepted':
      case 'assigned':
        return 'تم قبول الطلب وتعيين المندوب';
      case 'finalPricingApproved':
      case 'final_pricing_approved':
        return 'وافق العميل على السعر النهائي، جاري التوصيل';
      case 'onTheWay':
      case 'on_the_way':
        return 'المندوب في الطريق إليك';
      case 'rejectedByCourier':
      case 'rejected':
        return 'رفض المندوب الطلب';
      case 'arrivedToCustomer':
      case 'arrived':
        return 'وصل المندوب إلى موقع العميل';
      case 'delivered':
        return 'تم تسليم الطلب بنجاح';
      case 'cancelled':
      case 'cancelledByCustomer':
        return 'تم إلغاء الطلب';
      default:
        return status ?? 'قيد المعالجة';
    }
  }

  String _resolveCanonicalCourierId(String idOrName) {
    final clean = idOrName.trim();
    if (clean.isEmpty) return clean;
    for (final c in couriers) {
      final cId = (c['id'] ?? '').toString().trim();
      final cName = (c['name'] ?? '').toString().trim();
      final cUser = (c['username'] ?? '').toString().trim();
      if (cId == clean ||
          (cName.isNotEmpty && cName.toLowerCase() == clean.toLowerCase()) ||
          (cUser.isNotEmpty && cUser.toLowerCase() == clean.toLowerCase())) {
        if (cId.isNotEmpty) return cId;
      }
    }
    return clean;
  }

  Future<String> _resolveCanonicalCourierIdAsync(String idOrName) async {
    final local = _resolveCanonicalCourierId(idOrName);
    if (local != idOrName.trim()) return local;
    final clean = idOrName.trim();
    if (clean.isEmpty) return clean;
    try {
      final byId = await supabase
          .from('couriers')
          .select('id')
          .eq('id', clean)
          .maybeSingle()
          .timeout(_fastNetworkTimeout);
      if (byId != null && byId['id'] != null) {
        return byId['id'].toString().trim();
      }
    } catch (_) {}
    try {
      final byName = await supabase
          .from('couriers')
          .select('id')
          .ilike('name', clean)
          .maybeSingle()
          .timeout(_fastNetworkTimeout);
      if (byName != null && byName['id'] != null) {
        return byName['id'].toString().trim();
      }
    } catch (_) {}
    return clean;
  }

  bool _isRecentDispatch(String dedupeSignature) {
    final now = DateTime.now();
    _recentDispatchTimestamps.removeWhere(
      (_, ts) => now.difference(ts).inSeconds > 20,
    );
    if (_recentDispatchTimestamps.containsKey(dedupeSignature)) {
      return true;
    }
    _recentDispatchTimestamps[dedupeSignature] = now;
    return false;
  }

  String _canonicalEventGroup(String eventType) {
    switch (eventType.trim()) {
      case 'pricingSentToCustomer':
      case 'pricing_sent_to_customer':
      case 'pricing_sent':
        return 'pricing_sent';
      case 'finalPricingSentToCustomer':
      case 'final_pricing_sent_to_customer':
      case 'final_pricing_sent':
        return 'final_pricing_sent';
      case 'approvedByCustomer':
      case 'waitingCourierApproval':
      case 'waiting_courier_approval':
      case 'approved_by_customer':
      case 'finalPricingApproved':
      case 'final_pricing_approved':
        return 'approved_by_customer';
      case 'acceptedByCourier':
      case 'accepted':
      case 'assigned':
      case 'courier_assigned':
        return 'courier_assigned';
      case 'onTheWay':
      case 'on_the_way':
        return 'on_the_way';
      case 'arrivedToCustomer':
      case 'arrived':
        return 'arrived';
      case 'delivered':
        return 'delivered';
      case 'cancelled':
      case 'cancelledByCustomer':
      case 'cancelled_by_customer':
        return 'cancelled';
      case 'rejectedByCourier':
      case 'rejected':
        return 'rejected';
      case 'new_order':
      case 'admin_new_order':
      case 'waitingForPricing':
        return 'new_order';
      default:
        return eventType.trim();
    }
  }

  bool _isRecentOrderEventNotified(
    String role,
    String orderId,
    String eventGroup,
  ) {
    if (orderId.isEmpty || eventGroup.isEmpty) return false;
    final now = DateTime.now();
    _recentOrderStatusNotifTimestamps.removeWhere(
      (_, ts) => now.difference(ts).inSeconds > 15,
    );
    final sig = '$role|$orderId|$eventGroup';
    if (_recentOrderStatusNotifTimestamps.containsKey(sig)) {
      return true;
    }
    _recentOrderStatusNotifTimestamps[sig] = now;
    return false;
  }

  bool _matchesActiveRecipient(
    String targetRole,
    String rawRecipientId,
  ) {
    final cleanRole = targetRole.trim().toLowerCase();
    final activeRole = _currentRecipientRole();
    if (cleanRole.isNotEmpty && cleanRole != activeRole) {
      return false;
    }

    final cleanRecipient = rawRecipientId.trim();
    final activeId = _currentRecipientId().trim();

    if (activeRole == 'admin') {
      if (cleanRecipient.isEmpty || cleanRecipient.toLowerCase() == 'all') {
        return true;
      }
      if (activeId.isNotEmpty &&
          cleanRecipient.toLowerCase() == activeId.toLowerCase()) {
        return true;
      }
      return cleanRecipient.toLowerCase() == 'admin';
    }

    if (cleanRecipient.isEmpty || cleanRecipient.toLowerCase() == 'all') {
      return false;
    }

    if (activeRole == 'customer') {
      final normTarget = _normalizePhone(cleanRecipient);
      final normActive = _normalizePhone(activeId);
      return normActive.isNotEmpty &&
          normTarget.isNotEmpty &&
          normTarget == normActive;
    }

    if (activeRole == 'courier') {
      final canonicalTarget =
          _resolveCanonicalCourierId(cleanRecipient).toLowerCase();
      final canonicalActive =
          _resolveCanonicalCourierId(activeId).toLowerCase();
      final courierName =
          (currentCourier?['name'] ?? '').toString().trim().toLowerCase();
      return (canonicalActive.isNotEmpty && canonicalTarget == canonicalActive) ||
          (activeId.isNotEmpty &&
              cleanRecipient.toLowerCase() == activeId.toLowerCase()) ||
          (courierName.isNotEmpty && cleanRecipient.toLowerCase() == courierName);
    }

    return false;
  }

  Future<void> _dispatchUnifiedPushEvent({
    required String recipientType,
    required String recipientId,
    required String title,
    required String body,
    required String eventType,
    dynamic orderId,
    String? chatId,
  }) async {
    final cleanRole = recipientType.trim().toLowerCase();
    final rawRecipientId = recipientId.trim();
    final cleanTitle = title.trim();
    final cleanBody = body.trim();
    final cleanEvent = eventType.trim();

    if (!['customer', 'admin', 'courier'].contains(cleanRole)) return;
    if (rawRecipientId.isEmpty) return;
    if (cleanTitle.isEmpty && cleanBody.isEmpty) return;

    final canonicalRecipientId = cleanRole == 'courier'
        ? await _resolveCanonicalCourierIdAsync(rawRecipientId)
        : (cleanRole == 'customer'
            ? (_normalizePhone(rawRecipientId).isNotEmpty
                ? _normalizePhone(rawRecipientId)
                : rawRecipientId)
            : (rawRecipientId.isEmpty ? 'all' : rawRecipientId));

    final orderIdStr =
        (orderId != null && orderId.toString().trim().isNotEmpty)
            ? orderId.toString().trim()
            : '';
    final chatIdStr =
        (chatId != null && chatId.trim().isNotEmpty) ? chatId.trim() : '';

    final eventGroup = _canonicalEventGroup(cleanEvent);
    final dispatchKey = orderIdStr.isNotEmpty &&
            chatIdStr.isEmpty &&
            eventGroup != 'chat_message'
        ? '$cleanRole|$canonicalRecipientId|$orderIdStr|$eventGroup'
        : '$cleanRole|$canonicalRecipientId|$orderIdStr|$chatIdStr|$cleanTitle|$cleanBody';
    if (_isRecentDispatch(dispatchKey)) {
      return;
    }

    // These event groups are inserted into public.notifications by the
    // deployed Supabase triggers. The notifications trigger sends the single
    // FCM/system alert, so showing a local alert here would duplicate it.
    const serverManagedEventGroups = <String>{
      'new_order',
      'chat_message',
      'restaurant_rating',
      'pricing_sent',
      'final_pricing_sent',
      'approved_by_customer',
      'courier_assigned',
      'courier_reassigned',
      'on_the_way',
      'arrived',
      'delivered',
      'order_delivered',
      'cancelled',
      'order_cancelled',
      'rejected',
      'courier_rejected',
    };

    if (serverManagedEventGroups.contains(eventGroup) ||
        serverManagedEventGroups.contains(cleanEvent)) {
      return;
    }

    if (!_isDisposed && _matchesActiveRecipient(cleanRole, canonicalRecipientId)) {
      final isOpenChat =
          eventGroup == 'chat_message' && _isChatCurrentlyOpen(orderIdStr);
      if (!isOpenChat) {
        unawaited(NotificationService.showLocalNotification(
          cleanTitle,
          cleanBody,
          payload: orderIdStr.isNotEmpty ? orderIdStr : null,
          dedupeKey: 'push_local|$dispatchKey',
        ));
      }
    }
  }

  Future<void> sendAutoNotification({
    String? recipientType,
    String? recipientId,
    required String title,
    String? message,
    String? body,
    dynamic orderId,
    String? eventType,
  }) async {
    final content = (body ?? message ?? '').trim();
    if (title.trim().isEmpty && content.isEmpty) return;

    final resolvedRole = (recipientType ?? '').trim().isNotEmpty
        ? recipientType!.trim().toLowerCase()
        : 'admin';
    final resolvedId = (recipientId ?? '').trim().isNotEmpty
        ? recipientId!.trim()
        : 'all';

    unawaited(_dispatchUnifiedPushEvent(
      recipientType: resolvedRole,
      recipientId: resolvedId,
      title: title.trim(),
      body: content,
      eventType: (eventType ?? 'general').trim(),
      orderId: orderId,
    ));
  }

  int startHour = 8;
  int endHour = 24;
  int deliveryFee = 500;
  String storeName = 'Fast Delivery';
  bool storeIsOpenFlag = true;
  String storeTimezone = 'Asia/Aden';

  int get workStartHour => startHour;
  int get workEndHour => endHour;
  String customerSupportPhone = _supportLocalPhone;

  bool isDarkMode = true;
  void toggleTheme() {
    isDarkMode = !isDarkMode;
    _safeNotifyListeners(immediate: true);
  }

  ThemeMode get themeMode => isDarkMode ? ThemeMode.dark : ThemeMode.light;

  void setThemeMode(ThemeMode mode) {
    final next = (mode == ThemeMode.dark);
    if (isDarkMode == next) return;
    isDarkMode = next;
    _safeNotifyListeners(immediate: true);
  }

  String currentCity = 'تعز';
  void setCity(String city) {
    if (currentCity == city) return;
    currentCity = city;
    if (_userProfileData != null) {
      _userProfileData!['city'] = city;
      unawaited(_persistUserSessionToPrefs(_userProfileData!));
    }
    _safeNotifyListeners();
  }

  Stream<JsonList> getMessagesForOrder(dynamic orderId, [String? targetChat]) {
    final parsedId = int.tryParse(orderId.toString()) ?? orderId;
    return supabase
        .from('messages')
        .stream(primaryKey: ['id'])
        .eq('order_id', parsedId)
        .order('created_at', ascending: true)
        .map((rows) {
          return rows.map((row) => Map<String, dynamic>.from(row)).toList();
        });
  }

  void _handleIncomingChatMessage(
    Map<String, dynamic> msg, {
    bool showSystemLocal = true,
  }) {
    if (_isDisposed) return;
    final msgId = (msg['id'] ?? '').toString().trim();
    final sender = (msg['sender_type'] ?? '').toString().trim();
    final rawText = (msg['message_text'] ?? '').toString().trim();
    final orderId = msg['order_id']?.toString().trim() ?? '';
    if (rawText.isEmpty) return;

    if (msgId.isNotEmpty) {
      final msgKey = 'msg_seen_$msgId';
      if (_seenNotificationKeys.contains(msgKey)) return;
      _registerSeenNotificationKey(msgKey);
    }

    if (_isChatCurrentlyOpen(orderId)) {
      return;
    }

    final myPhone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
    final matchedOrder = orders.firstWhere(
      (o) => o['id']?.toString() == orderId,
      orElse: () => <String, dynamic>{},
    );
    final orderPhone = _normalizePhone(matchedOrder['phone']?.toString() ?? '');
    final assignedCourier = (matchedOrder['assigned_courier'] ??
            matchedOrder['driver_name'] ??
            '')
        .toString()
        .trim()
        .toLowerCase();
    final assignedCourierId =
        (matchedOrder['courier_id'] ?? '').toString().trim().toLowerCase();

    if (isAdminLoggedIn && currentCourier == null) {
      if (sender != 'admin') {
        final senderLabel = sender == 'courier' ? 'المندوب' : 'العميل';
        final preview = _formatChatNotificationPreview(rawText);
        addLocalNotification(
          'رسالة من $senderLabel على الطلب #$orderId 💬',
          preview,
          type: 'chat_message',
          orderId: orderId,
          persistToDb: false,
          showSystemLocal: showSystemLocal,
        );
      }
    } else if (currentCourier != null) {
      final myCourierName =
          (currentCourier!['name'] ?? '').toString().trim().toLowerCase();
      final myCourierId =
          (currentCourier!['id'] ?? '').toString().trim().toLowerCase();
      final isMyOrder =
          (myCourierName.isNotEmpty && assignedCourier == myCourierName) ||
              (myCourierId.isNotEmpty && assignedCourierId == myCourierId) ||
              (myCourierId.isNotEmpty && assignedCourier == myCourierId);
      if (isMyOrder && sender != 'courier') {
        final senderLabel = sender == 'admin' ? 'الإدارة' : 'العميل';
        final preview = _formatChatNotificationPreview(rawText);
        addLocalNotification(
          'رسالة من $senderLabel على الطلب #$orderId 💬',
          preview,
          type: 'chat_message',
          orderId: orderId,
          persistToDb: false,
          showSystemLocal: showSystemLocal,
        );
      }
    } else if (sender != 'customer' &&
        myPhone.isNotEmpty &&
        orderPhone == myPhone) {
      final senderLabel = sender == 'courier' ? 'المندوب' : 'الإدارة';
      final preview = _formatChatNotificationPreview(rawText);
      final customerTrackingCode =
          customerOrderTrackingCode(Map<String, dynamic>.from(matchedOrder));
      final customerOrderLabel = customerTrackingCode.isEmpty
          ? 'طلبك'
          : 'رمز $customerTrackingCode';
      addLocalNotification(
        'رسالة من $senderLabel بخصوص $customerOrderLabel 💬',
        preview,
        type: 'chat_message',
        orderId: orderId,
        persistToDb: false,
        showSystemLocal: showSystemLocal,
      );
    }
  }

  void listenToMessagesRealtime() {
    try {
      if (_messagesChannel != null) {
        unawaited(supabase.removeChannel(_messagesChannel!));
      }
      _messagesChannel = supabase
          .channel('public_messages_realtime_channel')
          .onPostgresChanges(
            event: PostgresChangeEvent.insert,
            schema: 'public',
            table: 'messages',
            callback: (payload) {
              if (_isDisposed) return;
              _handleIncomingChatMessage(
                Map<String, dynamic>.from(payload.newRecord),
                showSystemLocal: true,
              );
            },
          )
          .subscribe();
    } catch (e) {
      debugPrint('خطأ في Realtime الرسائل: $e');
    }
  }

  Future<void> sendChatMessage(
    dynamic orderId,
    String senderRole,
    String targetChat,
    String messageText,
  ) async {
    if (messageText.trim().isEmpty) return;

    final parsedId = int.tryParse(orderId.toString()) ?? orderId;
    final cleanText = messageText.trim();
    final notifPreview = _formatChatNotificationPreview(cleanText);
    const resolvedTarget = 'unified_order_chat';

    final verifiedSenderRole = (isAdminLoggedIn && currentCourier == null)
        ? 'admin'
        : (currentCourier != null ? 'courier' : 'customer');

    final newMessage = {
      'order_id': parsedId,
      'sender_type': verifiedSenderRole,
      'target_chat': resolvedTarget,
      'message_text': cleanText,
    };

    try {
      await supabase
          .from('messages')
          .insert(newMessage)
          .timeout(_fastNetworkTimeout);
      unawaited(() async {
        final orderRow = await supabase
            .from('orders')
            .select('phone, assigned_courier, driver_name, courier_id')
            .eq('id', parsedId)
            .maybeSingle()
            .timeout(_fastNetworkTimeout);

        final custPhone =
            _normalizePhone(orderRow?['phone']?.toString() ?? '');
        final courierId = (orderRow?['courier_id'] ??
                orderRow?['assigned_courier'] ??
                orderRow?['driver_name'] ??
                '')
            .toString()
            .trim();
        final hasCourier =
            courierId.isNotEmpty && courierId != 'لم يتم التعيين';

        if (verifiedSenderRole == 'customer') {
          await _dispatchUnifiedPushEvent(
            recipientType: 'admin',
            recipientId: 'all',
            title: 'رسالة من العميل على الطلب #$parsedId 💬',
            body: notifPreview,
            eventType: 'chat_message',
            orderId: parsedId,
            chatId: parsedId.toString(),
          );
          if (hasCourier) {
            await _dispatchUnifiedPushEvent(
              recipientType: 'courier',
              recipientId: courierId,
              title: 'رسالة من العميل على الطلب #$parsedId 💬',
              body: notifPreview,
              eventType: 'chat_message',
              orderId: parsedId,
              chatId: parsedId.toString(),
            );
          }
          return;
        }

        if (verifiedSenderRole == 'courier') {
          await _dispatchUnifiedPushEvent(
            recipientType: 'admin',
            recipientId: 'all',
            title: 'رسالة من المندوب على الطلب #$parsedId 💬',
            body: notifPreview,
            eventType: 'chat_message',
            orderId: parsedId,
            chatId: parsedId.toString(),
          );
          if (custPhone.isNotEmpty) {
            await _dispatchUnifiedPushEvent(
              recipientType: 'customer',
              recipientId: custPhone,
              title: 'رسالة من المندوب على الطلب #$parsedId 💬',
              body: notifPreview,
              eventType: 'chat_message',
              orderId: parsedId,
              chatId: parsedId.toString(),
            );
          }
          return;
        }

        if (custPhone.isNotEmpty) {
          await _dispatchUnifiedPushEvent(
            recipientType: 'customer',
            recipientId: custPhone,
            title: 'رسالة من الإدارة على الطلب #$parsedId 💬',
            body: notifPreview,
            eventType: 'chat_message',
            orderId: parsedId,
            chatId: parsedId.toString(),
          );
        }
        if (hasCourier) {
          await _dispatchUnifiedPushEvent(
            recipientType: 'courier',
            recipientId: courierId,
            title: 'رسالة من الإدارة على الطلب #$parsedId 💬',
            body: notifPreview,
            eventType: 'chat_message',
            orderId: parsedId,
            chatId: parsedId.toString(),
          );
        }
      }());
    } catch (e) {
      debugPrint('خطأ في إرسال الرسالة: $e');
    }
  }

  Future<void> updateCourierLiveLocation({
    required double latitude,
    required double longitude,
    dynamic orderId,
  }) async {
    if (currentCourier == null) return;
    final cleanCoords = _sanitizeLatLngPair(latitude, longitude);
    if (cleanCoords == null) return;

    final courierId = (currentCourier?['id'] ?? '').toString().trim();
    final courierName = (currentCourier?['name'] ?? '').toString().trim();
    if (courierId.isEmpty && courierName.isEmpty) return;

    final nowIso = DateTime.now().toUtc().toIso8601String();
    final payload = <String, dynamic>{
      if (courierId.isNotEmpty) 'courier_id': courierId,
      if (courierName.isNotEmpty) 'courier_name': courierName,
      'latitude': cleanCoords['latitude'],
      'longitude': cleanCoords['longitude'],
      if (orderId != null && orderId.toString().trim().isNotEmpty)
        'order_id': int.tryParse(orderId.toString()) ?? orderId,
      'updated_at': nowIso,
    };

    try {
      if (courierId.isNotEmpty) {
        await supabase
            .from('courier_locations')
            .upsert(payload, onConflict: 'courier_id')
            .timeout(_fastNetworkTimeout);
      } else {
        await supabase
            .from('courier_locations')
            .insert(payload)
            .timeout(_fastNetworkTimeout);
      }
    } catch (_) {
      try {
        final fallbackPayload = <String, dynamic>{
          if (courierId.isNotEmpty) 'courier_id': courierId,
          if (courierName.isNotEmpty) 'courier_name': courierName,
          'latitude': cleanCoords['latitude'],
          'longitude': cleanCoords['longitude'],
          'updated_at': nowIso,
        };
        if (courierId.isNotEmpty) {
          await supabase
              .from('courier_locations')
              .upsert(fallbackPayload, onConflict: 'courier_id')
              .timeout(_fastNetworkTimeout);
        } else {
          await supabase
              .from('courier_locations')
              .insert(fallbackPayload)
              .timeout(_fastNetworkTimeout);
        }
      } catch (e) {
        debugPrint('خطأ في تحديث موقع المندوب اللحظي: $e');
      }
    }
  }

  Future<JsonMapNullable> fetchCourierLiveLocation({
    String? courierId,
    String? courierName,
  }) async {
    final cleanId = (courierId ?? '').trim();
    final cleanName = (courierName ?? '').trim();
    if (cleanId.isEmpty && cleanName.isEmpty) return null;

    try {
      if (cleanId.isNotEmpty) {
        final byId = await supabase
            .from('courier_locations')
            .select()
            .eq('courier_id', cleanId)
            .order('updated_at', ascending: false)
            .limit(1)
            .maybeSingle()
            .timeout(_fastNetworkTimeout);
        if (byId != null) return Map<String, dynamic>.from(byId);
      }
      if (cleanName.isNotEmpty) {
        final byName = await supabase
            .from('courier_locations')
            .select()
            .ilike('courier_name', cleanName)
            .order('updated_at', ascending: false)
            .limit(1)
            .maybeSingle()
            .timeout(_fastNetworkTimeout);
        if (byName != null) return Map<String, dynamic>.from(byName);
      }
    } catch (e) {
      debugPrint('خطأ في جلب موقع المندوب: $e');
    }
    return null;
  }

  Stream<JsonMapNullable> watchCourierLocation({
    String? courierId,
    String? courierName,
  }) {
    final cleanId = (courierId ?? '').trim();
    final cleanName = (courierName ?? '').trim();

    if (cleanId.isNotEmpty) {
      return supabase
          .from('courier_locations')
          .stream(primaryKey: ['courier_id'])
          .eq('courier_id', cleanId)
          .map((rows) {
            if (rows.isEmpty) return null;
            return Map<String, dynamic>.from(rows.first);
          });
    }

    return supabase
        .from('courier_locations')
        .stream(primaryKey: ['courier_id']).map((rows) {
      if (rows.isEmpty) return null;
      if (cleanName.isEmpty) {
        return Map<String, dynamic>.from(rows.first);
      }
      for (final r in rows) {
        final name = (r['courier_name'] ?? '').toString().trim().toLowerCase();
        if (name == cleanName.toLowerCase()) {
          return Map<String, dynamic>.from(r);
        }
      }
      return null;
    });
  }

  Future<void> openFastWhatsApp({
    String message = 'مرحباً، أريد التواصل مع خدمة العملاء.',
  }) async {
    final intlPhone = _supportInternationalPhone;
    final uri = Uri.parse(
        'https://wa.me/$intlPhone?text=${Uri.encodeComponent(message)}');
    if (!await canLaunchUrl(uri)) {
      throw Exception('تعذر فتح واتساب.');
    }
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  void shareApp() {
    unawaited(Share.share(
      'حمل تطبيق Fast Delivery App - أسرع خدمة توصيل\nhttps://play.google.com/store/apps/details?id=com.maeen.fast_delivery',
      subject: 'تطبيق Fast Delivery App',
    ));
  }

  Future<bool> isLocationServiceEnabled() async {
    return await Geolocator.isLocationServiceEnabled();
  }

  Future<bool> openLocationSettingsDirectly() async {
    return await Geolocator.openLocationSettings();
  }

  Future<bool> openAppSettingsDirectly() async {
    return await Geolocator.openAppSettings();
  }

  Future<bool> requestLocationAndNotificationPermissions({
    bool openSettingsIfDisabled = false,
  }) async {
    var locationReady = false;
    try {
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        if (openSettingsIfDisabled) {
          await Geolocator.openLocationSettings();
        }
      } else {
        var locationPermission = await Geolocator.checkPermission();
        if (locationPermission == LocationPermission.denied) {
          locationPermission = await Geolocator.requestPermission()
              .timeout(_fastNetworkTimeout);
        }
        if (locationPermission == LocationPermission.deniedForever &&
            openSettingsIfDisabled) {
          await Geolocator.openAppSettings();
        }
        locationReady = locationPermission == LocationPermission.always ||
            locationPermission == LocationPermission.whileInUse;
      }

      var notificationStatus = await Permission.notification.status;
      if (!notificationStatus.isGranted) {
        notificationStatus = await Permission.notification
            .request()
            .timeout(_fastNetworkTimeout);
      }

      if (notificationStatus.isGranted) {
        try {
          unawaited(syncFcmTokenForCurrentUsers());
        } catch (e) {
          debugPrint('FCM Permission Sync Error: $e');
        }
      }
    } catch (e) {
      debugPrint('خطأ في الأذونات: $e');
    }
    return locationReady;
  }

  int _parseHourFromTimeValue(dynamic value, int fallbackHour) {
    if (value == null) return fallbackHour;
    if (value is int) return value;
    final str = value.toString().trim();
    final directInt = int.tryParse(str);
    if (directInt != null) return directInt;
    final parts = str.split(':');
    if (parts.isNotEmpty) {
      final parsed = int.tryParse(parts.first);
      if (parsed != null) return parsed;
    }
    return fallbackHour;
  }

  void _applyStoreSettingsRow(Map<String, dynamic> row) {
    if (row['store_name'] != null &&
        row['store_name'].toString().trim().isNotEmpty) {
      storeName = row['store_name'].toString().trim();
    }
    startHour = _parseHourFromTimeValue(row['open_time'], startHour);
    endHour = _parseHourFromTimeValue(row['close_time'], endHour);
    if (row['is_open'] != null) {
      storeIsOpenFlag =
          parseBoolValue(row['is_open'], fallback: storeIsOpenFlag);
    }
    if (row['timezone'] != null &&
        row['timezone'].toString().trim().isNotEmpty) {
      storeTimezone = row['timezone'].toString().trim();
    }
    unawaited(resetExpiredCouriersAttendanceIfNeeded());
  }

  Future<void> fetchStoreSettings() async {
    try {
      final feeResponse = await supabase
          .from('settings')
          .select()
          .maybeSingle()
          .timeout(_fastNetworkTimeout);
      if (feeResponse != null && feeResponse['delivery_fee'] != null) {
        deliveryFee =
            int.tryParse(feeResponse['delivery_fee'].toString()) ?? deliveryFee;
      }

      try {
        final storeResponse = await supabase
            .from('store_settings')
            .select()
            .limit(1)
            .maybeSingle()
            .timeout(_fastNetworkTimeout);
        if (storeResponse != null) {
          _applyStoreSettingsRow(Map<String, dynamic>.from(storeResponse));
        } else if (feeResponse != null) {
          startHour = _parseHourFromTimeValue(feeResponse['start_hour'], 8);
          endHour = _parseHourFromTimeValue(feeResponse['end_hour'], 24);
        }
      } catch (_) {
        if (feeResponse != null) {
          startHour = _parseHourFromTimeValue(feeResponse['start_hour'], 8);
          endHour = _parseHourFromTimeValue(feeResponse['end_hour'], 24);
        }
      }

      unawaited(resetExpiredCouriersAttendanceIfNeeded());
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في الإعدادات: $e');
    }
  }

  void listenToStoreSettingsRealtime() {
    try {
      if (_settingsSub != null) unawaited(_settingsSub!.cancel());
      if (_storeSettingsSub != null) unawaited(_storeSettingsSub!.cancel());

      _settingsSub =
          supabase.from('settings').stream(primaryKey: ['id']).listen((data) {
        if (_isDisposed) return;
        if (data.isNotEmpty) {
          if (data.first['delivery_fee'] != null) {
            deliveryFee =
                int.tryParse(data.first['delivery_fee'].toString()) ??
                    deliveryFee;
          }
          if (data.first['start_hour'] != null) {
            startHour =
                _parseHourFromTimeValue(data.first['start_hour'], startHour);
          }
          if (data.first['end_hour'] != null) {
            endHour = _parseHourFromTimeValue(data.first['end_hour'], endHour);
          }
          unawaited(resetExpiredCouriersAttendanceIfNeeded());
          _safeNotifyListeners();
        }
      });

      _storeSettingsSub = supabase
          .from('store_settings')
          .stream(primaryKey: ['id']).listen((data) {
        if (_isDisposed) return;
        if (data.isNotEmpty) {
          _applyStoreSettingsRow(Map<String, dynamic>.from(data.first));
          _safeNotifyListeners();
        }
      });
    } catch (e) {
      debugPrint('خطأ في الاستماع للإعدادات: $e');
    }
  }

  String _formatHourForStoreSettings(int hour) {
    final normalized = ((hour % 24) + 24) % 24;
    final hh = normalized.toString().padLeft(2, '0');
    return '$hh:00:00';
  }

  Future<void> _persistStoreSettingsToBackendOrSchema({
    required int start,
    required int end,
    int? fee,
    String? name,
    bool? isOpen,
  }) async {
    final targetFee = fee ?? deliveryFee;
    final targetName = (name ?? storeName).trim();
    final targetOpen = isOpen ?? storeIsOpenFlag;

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/admin/settings/store',
          {
            'store_name': targetName,
            'open_time': _formatHourForStoreSettings(start),
            'close_time': _formatHourForStoreSettings(end),
            'is_open': targetOpen,
            'timezone': storeTimezone.isNotEmpty ? storeTimezone : 'Asia/Aden',
            'delivery_fee': targetFee,
          },
          timeout: _fastNetworkTimeout,
        );
        return;
      } catch (_) {}
    }

    try {
      await supabase
          .from('store_settings')
          .upsert({
            'id': 1,
            'store_name': targetName,
            'open_time': _formatHourForStoreSettings(start),
            'close_time': _formatHourForStoreSettings(end),
            'is_open': targetOpen,
            'timezone': storeTimezone.isNotEmpty ? storeTimezone : 'Asia/Aden',
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          })
          .timeout(_fastNetworkTimeout);
    } catch (_) {}

    await supabase
        .from('settings')
        .upsert({
          'id': 1,
          'start_hour': start,
          'end_hour': end,
          'delivery_fee': targetFee,
        })
        .timeout(_fastNetworkTimeout);
  }

  Future<void> updateStoreHours(int start, int end) async {
    startHour = start;
    endHour = end;
    await resetExpiredCouriersAttendanceIfNeeded();
    _safeNotifyListeners();
    try {
      await _persistStoreSettingsToBackendOrSchema(start: start, end: end);
    } catch (e) {
      debugPrint('خطأ في حفظ أوقات الدوام: $e');
    }
  }

  Future<void> updateStoreSettings(int start, int end) async {
    await updateStoreHours(start, end);
  }

  Future<void> updateBusinessSettings({
    required int startHour,
    required int endHour,
    required int deliveryFee,
  }) async {
    this.startHour = startHour;
    this.endHour = endHour;
    this.deliveryFee = deliveryFee;
    await _persistStoreSettingsToBackendOrSchema(
      start: startHour,
      end: endHour,
      fee: deliveryFee,
    );
    await resetExpiredCouriersAttendanceIfNeeded();
    _safeNotifyListeners();
  }

  bool get isStoreOpen {
    if (!storeIsOpenFlag) return false;
    final nowUtc = DateTime.now().toUtc();
    final adenNow = nowUtc.add(const Duration(hours: 3));
    final currentHour = adenNow.hour;
    if (endHour > startHour) {
      return currentHour >= startHour && currentHour < endHour;
    } else if (endHour < startHour) {
      return currentHour >= startHour || currentHour < endHour;
    }
    return false;
  }

  // =========================================================================
  // نظام الحضور اليومي للمندوب والإغلاق التلقائي
  // =========================================================================

  String _adenDateKey([DateTime? dt]) {
    final aden = (dt ?? DateTime.now()).toUtc().add(const Duration(hours: 3));
    final y = aden.year.toString().padLeft(4, '0');
    final m = aden.month.toString().padLeft(2, '0');
    final d = aden.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  bool isCourierPresentToday(Map<String, dynamic> courier) {
    final status = (courier['status'] ?? '').toString().trim().toLowerCase();
    if (status == 'disabled') return false;

    final todayKey = _adenDateKey();
    final attendanceDate = (courier['attendance_date'] ??
            courier['last_active_date'] ??
            courier['active_date'] ??
            '')
        .toString()
        .trim();

    final hasTodayDate = attendanceDate.isNotEmpty &&
        attendanceDate.length >= 10 &&
        attendanceDate.substring(0, 10) == todayKey;

    if (attendanceDate.isNotEmpty &&
        attendanceDate.length >= 10 &&
        !hasTodayDate) {
      return false;
    }

    bool? parseFlag(dynamic v) {
      if (v == null) return null;
      return parseBoolValue(v, fallback: false);
    }

    final flag = parseFlag(courier['is_present_today']) ??
        parseFlag(courier['is_available_today']) ??
        parseFlag(courier['is_checked_in']) ??
        parseFlag(courier['is_online']) ??
        parseFlag(courier['available_today']) ??
        parseFlag(courier['is_available']);

    if (flag != null) {
      return flag && (hasTodayDate || attendanceDate.isEmpty);
    }

    return hasTodayDate ||
        status == 'available' ||
        status == 'present' ||
        status == 'active' ||
        courier['is_logged_in'] == true;
  }

  bool isCourierCheckedInToday(Map<String, dynamic> courier) {
    return isCourierPresentToday(courier);
  }

  String resolveCourierEffectiveStatus(
    Map<String, dynamic> courier, [
    dynamic extraArg,
  ]) {
    final rawStatus = (courier['status'] ?? '').toString().trim().toLowerCase();
    if (rawStatus == 'disabled') {
      return 'disabled';
    }
    if (!isCourierPresentToday(courier)) {
      return 'busy';
    }
    if (rawStatus == 'available' ||
        rawStatus == 'present' ||
        rawStatus == 'active') {
      return 'available';
    }
    return 'busy';
  }

  Future<void> setCourierDailyAttendance({
    required String courierId,
    required bool present,
  }) async {
    final cleanId = courierId.trim();
    if (cleanId.isEmpty) return;

    final todayKey = _adenDateKey();
    final newStatus = present ? 'available' : 'busy';

    for (final c in couriers) {
      if (c['id'].toString().trim() == cleanId) {
        c['is_present_today'] = present;
        c['is_available_today'] = present;
        c['is_available'] = present;
        c['attendance_date'] = present ? todayKey : '';
        c['last_active_date'] = present ? todayKey : '';
        c['status'] = newStatus;
      }
    }

    if (currentCourier != null &&
        currentCourier!['id'].toString().trim() == cleanId) {
      currentCourier = {
        ...currentCourier!,
        'is_present_today': present,
        'is_available_today': present,
        'is_available': present,
        'attendance_date': present ? todayKey : '',
        'last_active_date': present ? todayKey : '',
        'status': newStatus,
      };
      unawaited(_persistCourierSessionToPrefs(currentCourier!));
    }

    _safeNotifyListeners();

    try {
      await supabase
          .from('couriers')
          .update({
            'status': newStatus,
            'is_present_today': present,
            'attendance_date': present ? todayKey : null,
            'last_active_date': present ? todayKey : null,
          })
          .eq('id', cleanId)
          .timeout(_fastNetworkTimeout);
    } catch (_) {
      try {
        await supabase
            .from('couriers')
            .update({
              'status': newStatus,
              'is_present_today': present,
              'attendance_date': present ? todayKey : null,
            })
            .eq('id', cleanId)
            .timeout(_fastNetworkTimeout);
      } catch (__) {
        try {
          await supabase
              .from('couriers')
              .update({'status': newStatus})
              .eq('id', cleanId)
              .timeout(_fastNetworkTimeout);
        } catch (e) {
          debugPrint('خطأ في تحديث حضور المندوب: $e');
        }
      }
    }
  }

  Future<void> resetExpiredCouriersAttendanceIfNeeded() async {
    final todayKey = _adenDateKey();
    final storeOpenNow = isStoreOpen;

    final bool dayChanged = _lastAttendanceCheckDateKey != null &&
        _lastAttendanceCheckDateKey != todayKey;
    final bool storeJustClosed =
        _lastAttendanceStoreOpenState == true && !storeOpenNow;

    _lastAttendanceCheckDateKey = todayKey;
    _lastAttendanceStoreOpenState = storeOpenNow;

    if (couriers.isEmpty && currentCourier == null) return;

    bool anyChanged = false;
    final idsToResetInDb = <String>[];

    for (final c in couriers) {
      final status = (c['status'] ?? '').toString().trim().toLowerCase();
      if (status == 'disabled') continue;

      final cDate = (c['attendance_date'] ?? c['last_active_date'] ?? '')
          .toString()
          .trim();
      final bool staleDate = cDate.isNotEmpty &&
          cDate.length >= 10 &&
          cDate.substring(0, 10) != todayKey;

      if (dayChanged || staleDate || storeJustClosed) {
        final wasPresent = isCourierPresentToday(c);
        if (wasPresent || status == 'available' || staleDate) {
          c['is_present_today'] = false;
          c['is_available_today'] = false;
          c['is_available'] = false;
          c['attendance_date'] = '';
          c['last_active_date'] = '';
          c['status'] = 'busy';
          anyChanged = true;
          final idStr = (c['id'] ?? '').toString().trim();
          if (idStr.isNotEmpty) {
            idsToResetInDb.add(idStr);
          }
        }
      }
    }

    if (currentCourier != null) {
      final curStatus =
          (currentCourier!['status'] ?? '').toString().trim().toLowerCase();
      final curDate = (currentCourier!['attendance_date'] ??
              currentCourier!['last_active_date'] ??
              '')
          .toString()
          .trim();
      final bool curStaleDate = curDate.isNotEmpty &&
          curDate.length >= 10 &&
          curDate.substring(0, 10) != todayKey;

      if (curStatus != 'disabled' &&
          (dayChanged || curStaleDate || storeJustClosed)) {
        currentCourier = {
          ...currentCourier!,
          'is_present_today': false,
          'is_available_today': false,
          'is_available': false,
          'attendance_date': '',
          'last_active_date': '',
          'status': 'busy',
        };
        anyChanged = true;
        final curId = (currentCourier!['id'] ?? '').toString().trim();
        if (curId.isNotEmpty && !idsToResetInDb.contains(curId)) {
          idsToResetInDb.add(curId);
        }
        unawaited(_persistCourierSessionToPrefs(currentCourier!));
      }
    }

    if (anyChanged) {
      _safeNotifyListeners();
    }

    if (idsToResetInDb.isNotEmpty) {
      try {
        await supabase
            .from('couriers')
            .update({
              'status': 'busy',
              'is_present_today': false,
              'attendance_date': null,
              'last_active_date': null,
            })
            .inFilter('id', idsToResetInDb)
            .timeout(_fastNetworkTimeout);
      } catch (_) {
        for (final idStr in idsToResetInDb) {
          try {
            await supabase
                .from('couriers')
                .update({
                  'status': 'busy',
                  'is_present_today': false,
                  'attendance_date': null,
                })
                .eq('id', idStr)
                .timeout(_fastNetworkTimeout);
          } catch (__) {
            try {
              await supabase
                  .from('couriers')
                  .update({'status': 'busy'})
                  .eq('id', idStr)
                  .timeout(_fastNetworkTimeout);
            } catch (_) {}
          }
        }
      }
    }
  }

  void listenToCouriersRealtime() {
    try {
      if (_couriersChannel != null) {
        unawaited(supabase.removeChannel(_couriersChannel!));
        _couriersChannel = null;
      }
      if (!isAdminLoggedIn && currentCourier == null) return;

      _couriersChannel = supabase
          .channel('public_couriers_realtime_channel')
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'couriers',
            callback: (payload) {
              if (_isDisposed) return;
              if (payload.eventType == PostgresChangeEvent.delete) {
                final deletedId = payload.oldRecord['id']?.toString() ?? '';
                couriers.removeWhere((c) => c['id']?.toString() == deletedId);
                _safeNotifyListeners();
                return;
              }

              final updatedRow = Map<String, dynamic>.from(payload.newRecord);
              final rowId = updatedRow['id']?.toString().trim() ?? '';
              if (rowId.isEmpty) return;

              final idx = couriers.indexWhere(
                (c) => c['id']?.toString().trim() == rowId,
              );
              if (idx >= 0) {
                couriers[idx] = {
                  ...couriers[idx],
                  ...updatedRow,
                };
              } else {
                couriers.add(updatedRow);
              }

              if (currentCourier != null &&
                  currentCourier!['id']?.toString().trim() == rowId) {
                currentCourier = {
                  ...currentCourier!,
                  ...updatedRow,
                };
                unawaited(_persistCourierSessionToPrefs(currentCourier!));
              }

              _safeNotifyListeners();
            },
          )
          .subscribe();
    } catch (e) {
      debugPrint('خطأ في Realtime المناديب: $e');
    }
  }

  bool isAdminLoggedIn = false;

  Future<bool> loginAdminFromSupabase(String username, String password) async {
    _isManualAuthInProgress = true;
    try {
      final raw = username.trim().toLowerCase();
      final email = raw.contains('@') ? raw : '$raw@fast.com';

      isAdminLoggedIn = false;
      currentCourier = null;
      _activeCourierUsernameHint = null;
      _activeAdminRowId = null;

      final response = await supabase.auth
          .signInWithPassword(
            email: email,
            password: password,
          )
          .timeout(_authTimeout);

      if (response.user == null ||
          await _isCourierAccount(response.user, usernameInput: raw)) {
        await supabase.auth.signOut();
        isAdminLoggedIn = false;
        currentCourier = null;
        return false;
      }

      final verifiedAdmin = await _verifyAdminFromBackendOrSchema(
        response.user,
        loginInput: raw,
      );
      if (verifiedAdmin == null) {
        await supabase.auth.signOut();
        isAdminLoggedIn = false;
        currentCourier = null;
        return false;
      }

      isAdminLoggedIn = true;
      currentCourier = null;
      _activeAdminRowId = verifiedAdmin['id'];
      _syncNotificationServiceContext();
      await _syncAdminProfileFromAuth(
        response.user,
        verifiedAdminRow: verifiedAdmin,
      );
      await _loadSavedNotificationsForCurrentRole();
      unawaited(fetchNotificationsFromSupabase());
      listenToNotificationsRealtime();
      await fetchCouriersFromSupabase();
      listenToCouriersRealtime();
      unawaited(fetchAdminFinancialReports());
      listenToOrdersRealtime();
      _safeNotifyListeners();
      return true;
    } catch (e) {
      debugPrint('خطأ في دخول المشرف: $e');
      isAdminLoggedIn = false;
      return false;
    } finally {
      _isManualAuthInProgress = false;
    }
  }

  Future<void> logoutAdmin() async {
    _isManualAuthInProgress = true;
    try {
      final prevAdminId = _activeAdminRowId;
      await FcmPushService.clearTokenForCurrentUser(
        role: 'admin',
        rowId: prevAdminId,
      );

      if (_couriersChannel != null) {
        unawaited(supabase.removeChannel(_couriersChannel!));
        _couriersChannel = null;
      }

      isAdminLoggedIn = false;
      _activeCourierUsernameHint = null;
      _activeAdminRowId = null;
      await supabase.auth.signOut();
      _syncNotificationServiceContext();
      await _loadSavedNotificationsForCurrentRole();
      listenToNotificationsRealtime();
      if (userProfile != null) {
        unawaited(syncFcmTokenForCurrentUsers());
      }
      _safeNotifyListeners(immediate: true);
    } finally {
      _isManualAuthInProgress = false;
    }
  }

  Map<String, dynamic>? _userProfileData;
  JsonMapNullable get userProfile {
    if (_userProfileData == null) return null;
    return Map<String, dynamic>.from(_userProfileData!);
  }

  set userProfile(dynamic value) {
    if (value == null) {
      _userProfileData = null;
    } else if (value is Map) {
      _userProfileData = Map<String, dynamic>.from(value);
    }
  }

  String? lastOrderTrackingCode;

  dynamic get user => userProfile == null
      ? null
      : _UserMock(
          userProfile!['name']?.toString() ?? '',
          userProfile!['phone']?.toString() ?? '',
        );

  String? get currentUserId => userProfile?['phone']?.toString();

  void setUser({
    dynamic profile,
    String? name,
    String? phone,
    String? address,
  }) {
    final previousPhone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
    if (profile is Map) {
      userProfile = Map<String, dynamic>.from(profile);
    } else if (name != null || phone != null || address != null) {
      userProfile = {
        'name': name ?? userProfile?['name'] ?? '',
        'phone': phone ?? userProfile?['phone'] ?? '',
        'address': address ?? userProfile?['address'] ?? '',
        'city': currentCity,
      };
    }

    if (userProfile != null) {
      final cleanPhone =
          _normalizePhone(userProfile!['phone']?.toString() ?? '');
      if (previousPhone.isNotEmpty &&
          cleanPhone.isNotEmpty &&
          previousPhone != cleanPhone) {
        unawaited(FcmPushService.clearTokenForCurrentUser(
          role: 'customer',
          phone: previousPhone,
        ));
      }
      if (cleanPhone.isNotEmpty) {
        userProfile = {
          ...userProfile!,
          'phone': cleanPhone,
          'city': (userProfile!['city'] ?? currentCity).toString(),
        };
        _syncNotificationServiceContext();
        unawaited(_persistUserSessionToPrefs(userProfile!));
        unawaited(_loadSavedNotificationsForCurrentRole());
        unawaited(fetchNotificationsFromSupabase());
        listenToNotificationsRealtime();
        unawaited(fetchCourierAverages());
        if (!isAdminLoggedIn && currentCourier == null) {
          unawaited(syncFcmTokenForCurrentUsers());
        }
      }
    }

    _safeNotifyListeners(immediate: true);
  }

  Future<void> _persistUserSessionToPrefs(Map<String, dynamic> data) async {
    final prefs = await _getPrefs();
    await prefs.setString('userPhone', (data['phone'] ?? '').toString());
    await prefs.setString('userName', (data['name'] ?? '').toString());
    await prefs.setString('userAddress', (data['address'] ?? '').toString());
    await prefs.setString('userCity', (data['city'] ?? currentCity).toString());
  }

  Future<JsonMapNullable> fetchCustomerRecordByPhone(String phone) async {
    final cleanPhone = _normalizePhone(phone);
    if (!isValidCustomerPhone(cleanPhone)) return null;

    final formattedPhone = '+967$cleanPhone';
    final zeroPhone = '0$cleanPhone';
    final record = await supabase
        .from('customers')
        .select()
        .or('phone.eq.$cleanPhone,phone.eq.$formattedPhone,phone.eq.$zeroPhone')
        .maybeSingle()
        .timeout(_authTimeout);

    if (record == null) return null;

    final normalizedData = <String, dynamic>{
      'id': record['id'],
      'phone': cleanPhone,
      'name': record['name']?.toString() ?? '',
      'address': record['address']?.toString() ?? '',
      'city': currentCity,
    };

    userProfile = normalizedData;
    _syncNotificationServiceContext();
    unawaited(_persistUserSessionToPrefs(normalizedData));
    unawaited(fetchCourierAverages());
    if (!isAdminLoggedIn && currentCourier == null) {
      unawaited(syncFcmTokenForCurrentUsers());
    }
    unawaited(fetchUserAddressesFromSupabase());
    _safeNotifyListeners();
    return normalizedData;
  }

  Future<void> _loadUserSession() async {
    final prefs = await _getPrefs();
    final phone = prefs.getString('userPhone');
    final name = prefs.getString('userName');
    final address = prefs.getString('userAddress');
    final city = prefs.getString('userCity') ?? currentCity;

    if (phone != null && isValidCustomerPhone(phone)) {
      final cleanPhone = _normalizePhone(phone);
      userProfile = {
        'phone': cleanPhone,
        'name': name ?? '',
        'city': city,
        'address': address ?? '',
      };
      _syncNotificationServiceContext();
      await fetchUserAddressesFromSupabase();
      _safeNotifyListeners();

      try {
        final dbRecord = await fetchCustomerRecordByPhone(cleanPhone);
        if (dbRecord != null) {
          await restoreLastCustomerOrder();
          return;
        }
      } catch (e) {
        debugPrint('خطأ في جلب بيانات العميل: $e');
      }

      await restoreLastCustomerOrder();
    } else if (phone != null && phone.isNotEmpty) {
      // تنظيف أي رقم وهمي قديم مخزن مسبقاً
      await prefs.remove('userPhone');
      await prefs.remove('userName');
      await prefs.remove('userAddress');
      userProfile = null;
    }
  }

  Future<void> restoreLastCustomerOrder() async {
    final prefs = await _getPrefs();
    final orderId = prefs.getString('fast_last_order_id');
    final savedTracking = prefs.getString('fast_last_tracking_code');
    if (savedTracking != null && savedTracking.trim().isNotEmpty) {
      lastOrderTrackingCode = savedTracking.trim();
    }
    final phone = userProfile?['phone'];
    if (orderId == null && (savedTracking == null || savedTracking.isEmpty)) {
      return;
    }

    if (savedTracking != null && savedTracking.trim().isNotEmpty) {
      try {
        await trackOrderViaEdge(savedTracking.trim());
        return;
      } catch (_) {}
    }

    if (orderId != null && phone != null) {
      try {
        final response = await supabase
            .from('orders')
            .select()
            .eq('id', int.tryParse(orderId) ?? orderId)
            .maybeSingle()
            .timeout(_fastNetworkTimeout);
        if (response != null) {
          _upsertOrderInList(response);
          _safeNotifyListeners();
        }
      } catch (e) {
        debugPrint('تعذر استعادة الطلب: $e');
      }
    }
  }

  Future<bool> checkAndLoginCustomer(String phone) async {
    try {
      if (!isValidCustomerPhone(phone)) return false;
      final dbRecord = await fetchCustomerRecordByPhone(phone);
      return dbRecord != null;
    } catch (e) {
      return false;
    }
  }

  /// فحص وجود العميل في قاعدة البيانات بدون أي تأثير على الجلسة الحالية.
  Future<bool> _customerRecordExistsReadOnly(String cleanPhone) async {
    if (!isValidCustomerPhone(cleanPhone)) return false;
    final formattedPhone = '+967$cleanPhone';
    final zeroPhone = '0$cleanPhone';
    final record = await supabase
        .from('customers')
        .select('id')
        .or('phone.eq.$cleanPhone,phone.eq.$formattedPhone,phone.eq.$zeroPhone')
        .limit(1)
        .maybeSingle()
        .timeout(_authTimeout);
    return record != null;
  }

  Future<JsonMap> requestOtpForPhone(String phone) async {
    final cleanPhone = _validateAndNormalizePhone(phone);
    final internationalPhone = '967$cleanPhone';

    // فحص وجود الرقم للقراءة فقط: لا يجوز تغيير جلسة المستخدم الحالية
    // (userProfile) قبل نجاح التحقق من OTP، لذلك لا نستخدم
    // fetchCustomerRecordByPhone هنا لأنها تستبدل بيانات الحساب الحالي.
    var existsInDb = false;
    try {
      existsInDb = await _customerRecordExistsReadOnly(cleanPhone);
    } catch (_) {
      existsInDb = false;
    }

    if (_useSandboxOtpProvider) {
      throw Exception(
          'تم إيقاف الدخول التجريبي، يرجى تفعيل مزود التحقق الفعلي.');
    }

    final res = await ApiService.sendWhatsappOtp(
      phoneNumber: internationalPhone,
    ).timeout(_authTimeout);
    _safeNotifyListeners();
    return {
      'exists': existsInDb,
      'provider': 'whatsapp_cloud_api',
      'is_sandbox': false,
      'message': res['message']?.toString().isNotEmpty == true
          ? res['message'].toString()
          : 'تم إرسال رمز التحقق عبر واتساب إلى +$internationalPhone',
    };
  }

  Future<bool> verifyOtpAndLogin(String phone, String enteredOtp) async {
    final code = enteredOtp.trim();
    if (code.length < 4) return false;
    final cleanPhone = _validateAndNormalizePhone(phone);

    if (_useSandboxOtpProvider) {
      return false;
    }

    final internationalPhone = '967$cleanPhone';
    var isValid = false;

    try {
      final verifyRes = await ApiService.verifyWhatsappOtp(
        phoneNumber: internationalPhone,
        otpCode: code,
      ).timeout(_authTimeout);
      isValid = verifyRes['verified'] == true ||
          verifyRes['ok'] == true ||
          verifyRes['success'] == true;
    } catch (e) {
      debugPrint('فشل التحقق عبر واتساب: $e');
      rethrow;
    }

    if (!isValid) return false;

    await _setVerifiedOtpPhone(cleanPhone);

    final previousPhone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
    if (previousPhone.isNotEmpty && previousPhone != cleanPhone) {
      await FcmPushService.clearTokenForCurrentUser(
        role: 'customer',
        phone: previousPhone,
      );
    }

    JsonMapNullable dbRecord;
    try {
      dbRecord = await fetchCustomerRecordByPhone(cleanPhone);
    } catch (_) {
      dbRecord = null;
    }

    if (dbRecord != null) {
      unawaited(fetchOrders());
      unawaited(restoreLastCustomerOrder());
      unawaited(fetchNotificationsFromSupabase());
      listenToOrdersRealtime();
      listenToNotificationsRealtime();
      _safeNotifyListeners(immediate: true);
      return true;
    }

    userProfile = {
      'phone': cleanPhone,
      'name': '',
      'address': '',
      'city': currentCity,
    };
    _syncNotificationServiceContext();
    unawaited(_persistUserSessionToPrefs(userProfile!));

    unawaited(() async {
      try {
        await supabase
            .from('customers')
            .upsert({
              'phone': cleanPhone,
              'name': '',
              'address': '',
            }, onConflict: 'phone')
            .timeout(_authTimeout);
      } catch (e) {
        debugPrint('خطأ في إنشاء سجل العميل في customers: $e');
      }
    }());

    unawaited(fetchOrders());
    unawaited(fetchNotificationsFromSupabase());
    listenToOrdersRealtime();
    listenToNotificationsRealtime();
    unawaited(fetchCourierAverages());
    if (!isAdminLoggedIn && currentCourier == null) {
      unawaited(syncFcmTokenForCurrentUsers());
    }
    unawaited(fetchUserAddressesFromSupabase());
    _safeNotifyListeners(immediate: true);
    return true;
  }

  /// تحديث بيانات العميل مع منع الأرقام الوهمية وإلزام OTP عند تغيير الرقم
  Future<void> updateUser({
    String? name,
    String? address,
    String? phone,
    bool otpVerified = false,
  }) async {
    final currentPhone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
    String resolvedPhone = currentPhone;

    if (phone != null && phone.trim().isNotEmpty) {
      final cleanNewPhone = _validateAndNormalizePhone(phone);
      if (currentPhone.isNotEmpty && cleanNewPhone != currentPhone) {
        final verifiedNow = otpVerified || isPhoneOtpVerified(cleanNewPhone);
        if (!verifiedNow) {
          throw Exception(
            'تغيير رقم الجوال يتطلب التحقق من رمز OTP أولاً.',
          );
        }
      }
      resolvedPhone = cleanNewPhone;
    }

    if (!isValidCustomerPhone(resolvedPhone) && !isPhoneOtpVerified(resolvedPhone)) {
      throw Exception(
        'يرجى إدخال رقم جوال حقيقي وتأكيده عبر OTP أولاً.',
      );
    }

    final resolvedName =
        (name ?? userProfile?['name']?.toString() ?? '').trim();
    final resolvedAddress =
        (address ?? userProfile?['address']?.toString() ?? '').trim();

    userProfile = {
      ...?userProfile,
      'phone': resolvedPhone,
      'name': resolvedName,
      'address': resolvedAddress,
      'city': currentCity,
    };

    await saveUserProfileDetails(resolvedName, resolvedAddress);
  }

  Future<void> saveUserProfileDetails(String name, String address) async {
    final cleanPhone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
    if (!isValidCustomerPhone(cleanPhone)) {
      throw Exception(
        'لا يمكن حفظ البيانات بدون رقم جوال صحيح وموثق.',
      );
    }

    final cleanName = name.trim();
    final cleanAddress = address.trim();

    userProfile = {
      ...?userProfile,
      'name': cleanName,
      'address': cleanAddress,
      'phone': cleanPhone,
      'city': currentCity,
    };
    _syncNotificationServiceContext();

    unawaited(_persistUserSessionToPrefs(userProfile!));
    _safeNotifyListeners(immediate: true);

    try {
      await supabase
          .from('customers')
          .upsert({
            'phone': cleanPhone,
            'name': cleanName,
            'address': cleanAddress,
          }, onConflict: 'phone')
          .timeout(_authTimeout);

      unawaited(requestLocationAndNotificationPermissions());
      if (!isAdminLoggedIn && currentCourier == null) {
        unawaited(syncFcmTokenForCurrentUsers());
      }
    } catch (e) {
      debugPrint('خطأ في حفظ بيانات العميل: $e');
      rethrow;
    }
  }

  Future<void> logoutUser() async {
    final prevPhone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
    final prevId = userProfile?['id'];
    if (prevPhone.isNotEmpty || prevId != null) {
      try {
        await FcmPushService.clearTokenForCurrentUser(
          role: 'customer',
          rowId: prevId,
          phone: prevPhone.isNotEmpty ? prevPhone : null,
        ).timeout(_authTimeout);
      } catch (_) {}
    }

    _userProfileData = null;
    lastOrderTrackingCode = null;
    selectedCategory = null;
    orders.clear();
    _userAddresses.clear();
    ratedCourierOrderIds.clear();
    ratedCourierOrderStars.clear();
    _cartItems.clear();
    couponDiscountAmount = 0.0;
    activeCouponCode = null;
    notifications = [];
    await _setVerifiedOtpPhone(null);

    final prefs = await _getPrefs();
    await prefs.remove('userPhone');
    await prefs.remove('userName');
    await prefs.remove('userAddress');
    await prefs.remove('userCity');
    await prefs.remove('fast_last_order_id');
    await prefs.remove('fast_last_tracking_code');
    await prefs.remove('user_saved_addresses_json');

    _syncNotificationServiceContext();
    listenToNotificationsRealtime();
    _safeNotifyListeners(immediate: true);
  }

  /// اسم بديل واضح لتسجيل خروج العميل لسهولة الاستدعاء من أي شاشة
  Future<void> logoutCustomer() async {
    await logoutUser();
  }

  Map<String, dynamic>? _currentCourierData;
  JsonMapNullable get currentCourier {
    if (_currentCourierData == null) return null;
    return Map<String, dynamic>.from(_currentCourierData!);
  }

  set currentCourier(dynamic value) {
    if (value == null) {
      _currentCourierData = null;
    } else if (value is Map) {
      _currentCourierData = Map<String, dynamic>.from(value);
    }
  }

  List<Map<String, dynamic>> couriers = [];

  Future<void> _persistCourierSessionToPrefs(Map<String, dynamic> row) async {
    try {
      final prefs = await _getPrefs();
      await prefs.setString('loggedCourierId', (row['id'] ?? '').toString());
      await prefs.setString('courierSessionJson', jsonEncode(row));
    } catch (_) {}
  }

  Future<JsonMapNullable> _findCourierRecordForUser(
    User user, {
    String? usernameInput,
  }) async {
    final byAuthId = await supabase
        .from('couriers')
        .select()
        .eq('auth_user_id', user.id)
        .maybeSingle()
        .timeout(_authTimeout);
    if (byAuthId != null) {
      return Map<String, dynamic>.from(byAuthId);
    }

    final email = (user.email ?? '').trim().toLowerCase();
    final emailPrefix =
        email.contains('@') ? email.split('@').first.trim() : email;
    final cleanInput = (usernameInput ?? _activeCourierUsernameHint ?? '')
        .trim()
        .toLowerCase();
    final inputPrefix = cleanInput.contains('@')
        ? cleanInput.split('@').first.trim()
        : cleanInput;

    final candidates = <String>{
      if (cleanInput.isNotEmpty) cleanInput,
      if (inputPrefix.isNotEmpty) inputPrefix,
      if (emailPrefix.isNotEmpty) emailPrefix,
    };

    for (final candidate in candidates) {
      final byUsername = await supabase
          .from('couriers')
          .select()
          .ilike('username', candidate)
          .maybeSingle()
          .timeout(_authTimeout);
      if (byUsername != null) {
        unawaited(() async {
          try {
            await supabase
                .from('couriers')
                .update({'auth_user_id': user.id})
                .eq('id', byUsername['id'])
                .timeout(_authTimeout);
          } catch (_) {}
        }());
        return Map<String, dynamic>.from(byUsername);
      }
    }

    return null;
  }

  Future<void> _loadCourierSession({String? usernameInput}) async {
    final user = supabase.auth.currentUser;
    if (user == null) return;
    try {
      final row = await _findCourierRecordForUser(
        user,
        usernameInput: usernameInput,
      );
      if (row != null && row['status']?.toString() != 'disabled') {
        isAdminLoggedIn = false;
        currentCourier = {
          ...Map<String, dynamic>.from(row),
          'is_logged_in': true,
        };
        await resetExpiredCouriersAttendanceIfNeeded();
        _syncNotificationServiceContext();
        unawaited(_persistCourierSessionToPrefs(currentCourier!));
        unawaited(syncFcmTokenForCurrentUsers());
        _safeNotifyListeners();
      }
    } catch (e) {
      debugPrint('تعذر استعادة جلسة المندوب: $e');
    }
  }

  String _courierTurnKey(Map<String, dynamic> courier) {
    final name = (courier['name'] ?? '').toString().trim().toLowerCase();
    if (name.isNotEmpty) return 'name:$name';
    return 'id:${(courier['id'] ?? '').toString().trim().toLowerCase()}';
  }

  DateTime? _parseOrderTimeForCourier(Map<String, dynamic> order) {
    for (final key in ['updated_at', 'created_at']) {
      final raw = order[key]?.toString().trim() ?? '';
      if (raw.isNotEmpty) {
        final parsed = DateTime.tryParse(raw);
        if (parsed != null) return parsed.toUtc();
      }
    }
    return null;
  }

  Map<String, DateTime> get courierLastAssignedAt {
    final Map<String, DateTime> lastAssigned = {};
    for (final order in orders) {
      final status = (order['status'] ?? '').toString().trim();
      if (status == 'cancelled' || status == 'cancelledByCustomer') {
        continue;
      }

      final assignedName =
          (order['assigned_courier'] ?? order['driver_name'] ?? '')
              .toString()
              .trim()
              .toLowerCase();
      final assignedId =
          (order['courier_id'] ?? '').toString().trim().toLowerCase();

      final orderTime = _parseOrderTimeForCourier(order);
      if (orderTime == null) continue;

      for (final c in couriers) {
        final cName = (c['name'] ?? '').toString().trim().toLowerCase();
        final cId = (c['id'] ?? '').toString().trim().toLowerCase();
        final matches = (assignedName.isNotEmpty && cName == assignedName) ||
            (assignedId.isNotEmpty && cId == assignedId);
        if (matches) {
          final key = _courierTurnKey(c);
          final prev = lastAssigned[key];
          if (prev == null || orderTime.isAfter(prev)) {
            lastAssigned[key] = orderTime;
          }
        }
      }
    }
    return lastAssigned;
  }

  List<Map<String, dynamic>> get couriersInTurnOrder {
    final lastAssigned = courierLastAssignedAt;
    final list = List<Map<String, dynamic>>.from(couriers);

    list.sort((a, b) {
      final keyA = _courierTurnKey(a);
      final keyB = _courierTurnKey(b);
      final timeA = lastAssigned[keyA];
      final timeB = lastAssigned[keyB];

      if (timeA == null && timeB == null) {
        final idA = int.tryParse((a['id'] ?? '').toString());
        final idB = int.tryParse((b['id'] ?? '').toString());
        if (idA != null && idB != null && idA != idB) {
          return idA.compareTo(idB);
        }
        return (a['name'] ?? '')
            .toString()
            .compareTo((b['name'] ?? '').toString());
      }
      if (timeA == null) return -1;
      if (timeB == null) return 1;
      if (timeA != timeB) return timeA.compareTo(timeB);
      return (a['name'] ?? '')
          .toString()
          .compareTo((b['name'] ?? '').toString());
    });

    return list;
  }

  Future<void> fetchCouriersFromSupabase() async {
    if (!isAdminLoggedIn && currentCourier == null) {
      return;
    }
    try {
      final response = await supabase
          .from('couriers')
          .select()
          .timeout(_fastNetworkTimeout);
      couriers = List<Map<String, dynamic>>.from(response);
      if (currentCourier == null && supabase.auth.currentUser != null) {
        await _loadCourierSession(usernameInput: _activeCourierUsernameHint);
      }
      await resetExpiredCouriersAttendanceIfNeeded();
      unawaited(fetchCourierAverages());
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في جلب المناديب: $e');
    }
  }

  Future<void> addCourier(
    String name,
    String phone,
    String username,
    String password,
  ) async {
    final cleanName = name.trim();
    final cleanPhone = _normalizePhone(phone);
    final cleanUsername = username.trim().toLowerCase();

    if (cleanName.length < 2) {
      throw Exception('يرجى إدخال اسم مندوب صحيح.');
    }
    if (cleanPhone.isEmpty) {
      throw Exception('يرجى إدخال رقم هاتف صحيح للمندوب.');
    }
    if (!RegExp(r'^[a-z0-9_.-]{3,32}$').hasMatch(cleanUsername)) {
      throw Exception(
        'اسم المستخدم يجب أن يكون 3-32 حرفاً إنجليزياً أو أرقاماً.',
      );
    }
    if (password.length < 10 || password.length > 72) {
      throw Exception('كلمة مرور المندوب يجب أن تكون بين 10 و 72 حرفاً.');
    }

    if (_hasConfiguredBackend) {
      final res = await _postBackend(
        '/api/admin/couriers',
        {
          'name': cleanName,
          'phone': cleanPhone,
          'username': cleanUsername,
          'password': password,
        },
        timeout: _fastNetworkTimeout,
      );

      if (res['success'] == false) {
        throw Exception(res['error']?.toString() ?? 'تعذر إضافة المندوب.');
      }

      await fetchCouriersFromSupabase();
      return;
    }

    await _invokeEdgeFunction('admin-create-courier', {
      'name': cleanName,
      'phone': cleanPhone,
      'username': cleanUsername,
      'password': password,
    });

    await fetchCouriersFromSupabase();
  }

  Future<void> updateCourier(DeliveryModel courier) async {
    final status = !courier.isEnabled
        ? 'disabled'
        : (courier.isAvailable ? 'available' : 'busy');

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/admin/couriers/${Uri.encodeComponent(courier.id)}/update',
          {
            'name': courier.name.trim(),
            'phone': courier.phone.trim(),
            'status': status,
          },
          timeout: _fastNetworkTimeout,
        );
        await fetchCouriersFromSupabase();
        return;
      } catch (_) {}
    }

    await supabase
        .from('couriers')
        .update({
          'name': courier.name.trim(),
          'phone': _normalizePhone(courier.phone),
          'status': status,
        })
        .eq('id', courier.id)
        .timeout(_fastNetworkTimeout);

    await fetchCouriersFromSupabase();
  }

  Future<void> setCourierAvailability(String courierId, bool available) async {
    final status = available ? 'available' : 'busy';
    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/admin/couriers/${Uri.encodeComponent(courierId)}/status',
          {
            'status': status,
          },
          timeout: _fastNetworkTimeout,
        );
        await fetchCouriersFromSupabase();
        return;
      } catch (_) {}
    }

    await supabase
        .from('couriers')
        .update({'status': status})
        .eq('id', courierId)
        .timeout(_fastNetworkTimeout);
    await fetchCouriersFromSupabase();
  }

  Future<void> removeCourier(String courierId) async {
    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/admin/couriers/${Uri.encodeComponent(courierId)}/delete',
          {},
          timeout: _fastNetworkTimeout,
        );
        await fetchCouriersFromSupabase();
        return;
      } catch (_) {}
    }

    await supabase
        .from('couriers')
        .delete()
        .eq('id', courierId)
        .timeout(_fastNetworkTimeout);
    await fetchCouriersFromSupabase();
  }

  Future<void> settleCourierEarnings(String courierName) async {
    try {
      final cleanCourierName = courierName.trim();
      if (cleanCourierName.isEmpty) {
        throw Exception('اسم المندوب مطلوب لتسوية المستحقات.');
      }

      if (_hasConfiguredBackend) {
        try {
          await _postBackend(
            '/api/admin/couriers/settle',
            {
              'courier_name': cleanCourierName,
            },
            timeout: _fastNetworkTimeout,
          );
          await fetchOrders();
          unawaited(fetchAdminFinancialReports());
          _safeNotifyListeners();
          return;
        } catch (_) {}
      }

      final unsettled = await supabase
          .from('orders')
          .select('id, delivery_fee')
          .eq('assigned_courier', cleanCourierName)
          .eq('status', 'delivered')
          .eq('is_settled', false)
          .timeout(_fastNetworkTimeout);

      final list = List<Map<String, dynamic>>.from(unsettled);
      var total = 0.0;
      for (final o in list) {
        total += double.tryParse(o['delivery_fee']?.toString() ?? '0') ?? 0.0;
      }

      if (list.isNotEmpty) {
        await supabase
            .from('orders')
            .update({'is_settled': true})
            .eq('assigned_courier', cleanCourierName)
            .eq('status', 'delivered')
            .eq('is_settled', false)
            .timeout(_fastNetworkTimeout);

        try {
          await supabase
              .from('courier_settlements')
              .insert({
                'courier_name': cleanCourierName,
                'orders_count': list.length,
                'total_amount': total,
              })
              .timeout(_fastNetworkTimeout);
        } catch (_) {}
      }

      await fetchOrders();
      unawaited(fetchAdminFinancialReports());
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في تسوية أرباح المندوب: $e');
      rethrow;
    }
  }

  Future<bool> loginCourier(String username, String password) async {
    _isManualAuthInProgress = true;
    try {
      final raw = username.trim().toLowerCase();
      final cleanPass = password.trim();
      if (raw.isEmpty || cleanPass.isEmpty) {
        return false;
      }

      isAdminLoggedIn = false;
      currentCourier = null;
      _activeCourierUsernameHint = raw;

      final prefix = raw.contains('@') ? raw.split('@').first.trim() : raw;
      final emailCandidates = <String>{
        if (raw.contains('@')) raw,
        if (prefix.isNotEmpty) '$prefix@courier.fast.local',
        if (prefix.isNotEmpty) '$prefix@fast.com',
      }.where((e) => e.isNotEmpty).toList();

      User? authenticatedUser;
      for (final candidateEmail in emailCandidates) {
        try {
          final auth = await supabase.auth
              .signInWithPassword(
                email: candidateEmail,
                password: cleanPass,
              )
              .timeout(_authTimeout);
          if (auth.user != null) {
            authenticatedUser = auth.user;
            break;
          }
        } catch (e) {
          debugPrint('محاولة دخول مندوب بالبريد $candidateEmail: $e');
        }
      }

      if (authenticatedUser == null) {
        isAdminLoggedIn = false;
        currentCourier = null;
        _activeCourierUsernameHint = null;
        return false;
      }

      final row = await _findCourierRecordForUser(
        authenticatedUser,
        usernameInput: prefix.isNotEmpty ? prefix : raw,
      );

      if (row == null || row['status']?.toString() == 'disabled') {
        try {
          await supabase.auth.signOut();
        } catch (_) {}
        isAdminLoggedIn = false;
        currentCourier = null;
        _activeCourierUsernameHint = null;
        return false;
      }

      isAdminLoggedIn = false;
      currentCourier = {
        ...Map<String, dynamic>.from(row),
        'is_logged_in': true,
      };
      await resetExpiredCouriersAttendanceIfNeeded();
      _syncNotificationServiceContext();
      unawaited(_persistCourierSessionToPrefs(currentCourier!));
      await _loadSavedNotificationsForCurrentRole();
      unawaited(fetchNotificationsFromSupabase());
      unawaited(fetchCourierAverages());
      listenToNotificationsRealtime();
      listenToCouriersRealtime();

      unawaited(() async {
        try {
          await supabase
              .from('couriers')
              .update({
                'is_logged_in': true,
                'auth_user_id': authenticatedUser!.id,
              })
              .eq('id', row['id'])
              .timeout(_authTimeout);
        } catch (_) {}
      }());

      unawaited(syncFcmTokenForCurrentUsers());
      listenToOrdersRealtime();
      _safeNotifyListeners();
      return true;
    } catch (e) {
      debugPrint('خطأ في دخول المندوب: $e');
      isAdminLoggedIn = false;
      currentCourier = null;
      return false;
    } finally {
      _isManualAuthInProgress = false;
    }
  }

  Future<void> logoutCourier() async {
    _isManualAuthInProgress = true;
    try {
      final prevCourierId = currentCourier?['id'];
      final prevCourierPhone =
          _normalizePhone(currentCourier?['phone']?.toString() ?? '');
      if (prevCourierId != null || prevCourierPhone.isNotEmpty) {
        await FcmPushService.clearTokenForCurrentUser(
          role: 'courier',
          rowId: prevCourierId,
          phone: prevCourierPhone.isNotEmpty ? prevCourierPhone : null,
        );
      }

      if (prevCourierId != null) {
        try {
          await supabase
              .from('couriers')
              .update({'is_logged_in': false})
              .eq('id', prevCourierId)
              .timeout(_authTimeout);
        } catch (e) {
          debugPrint('خطأ في تحرير جلسة المندوب: $e');
        }
      }

      if (_couriersChannel != null) {
        unawaited(supabase.removeChannel(_couriersChannel!));
        _couriersChannel = null;
      }

      currentCourier = null;
      isAdminLoggedIn = false;
      _activeCourierUsernameHint = null;
      await supabase.auth.signOut();
      final prefs = await _getPrefs();
      await prefs.remove('loggedCourierId');
      await prefs.remove('courierSessionJson');
      _syncNotificationServiceContext();
      await _loadSavedNotificationsForCurrentRole();
      listenToNotificationsRealtime();
      if (userProfile != null) {
        unawaited(syncFcmTokenForCurrentUsers());
      }
      _safeNotifyListeners(immediate: true);
    } finally {
      _isManualAuthInProgress = false;
    }
  }

  final List<CartItemModel> _cartItems = [];
  List<CartItemModel> get cartItems => List.unmodifiable(_cartItems);

  int get totalCartItemsCount =>
      _cartItems.fold(0, (sum, item) => sum + item.quantity);

  double get totalAmount =>
      _cartItems.fold(0.0, (sum, item) => sum + item.lineTotal);

  int getProductQuantityInCart(String productId) {
    final index = _cartItems.indexWhere((item) => item.id == productId);
    if (index >= 0) return _cartItems[index].quantity;
    return 0;
  }

  void addToCart(CartItemModel item) {
    // بعض الشاشات تضع اسم المطعم في restaurantId وتترك restaurantName فارغاً،
    // فنوحّد الحقلين هنا حتى يصل اسم المطعم لكل الشاشات.
    if (item.restaurantName.trim().isEmpty) {
      final storeName = OrderTextUtils.cartItemStoreName(item);
      if (storeName.isNotEmpty) {
        item = item.copyWith(restaurantName: storeName);
      }
    }
    final index = _cartItems.indexWhere((element) => element.id == item.id);
    if (index >= 0) {
      _cartItems[index].quantity += item.quantity;
    } else {
      _cartItems.add(item);
    }
    _safeNotifyListeners();
  }

  void addCustomOrderToCart({
    String? customName,
    String? title,
    String description = '',
    double? price,
    double? estimatedPrice,
    int quantity = 1,
    String restaurantName = 'طلب خاص',
    String restaurantId = '',
    String unit = '',
    String imageUrl = '',
    bool isVariablePrice = false,
  }) {
    final resolvedTitle = (customName ?? title ?? 'طلب خاص').trim();
    final resolvedPrice = price ?? estimatedPrice ?? 0.0;
    final id = 'custom_${DateTime.now().millisecondsSinceEpoch}';
    addToCart(CartItemModel(
      id: id,
      name: resolvedTitle,
      description: description.trim(),
      price: resolvedPrice < 0 ? 0.0 : resolvedPrice,
      quantity: quantity < 1 ? 1 : quantity,
      restaurantId: restaurantId.trim(),
      restaurantName: restaurantName.trim(),
      unit: unit.trim(),
      imageUrl: imageUrl.trim(),
      isVariablePrice: isVariablePrice,
    ));
  }

  void updateCartQuantity(String productId, int quantity) {
    final index = _cartItems.indexWhere((element) => element.id == productId);
    if (index >= 0) {
      if (quantity <= 0) {
        _cartItems.removeAt(index);
      } else {
        _cartItems[index].quantity = quantity;
      }
      _safeNotifyListeners();
    }
  }

  void updateQuantity(
    String productId,
    int deltaOrQuantity, {
    bool isAbsolute = false,
  }) {
    final index = _cartItems.indexWhere((element) => element.id == productId);
    if (index < 0) return;
    final nextQty = isAbsolute
        ? deltaOrQuantity
        : (_cartItems[index].quantity + deltaOrQuantity);
    updateCartQuantity(productId, nextQty);
  }

  void incrementProductQuantity(ProductModel product) {
    final index = _cartItems.indexWhere((item) => item.id == product.id);
    if (index >= 0) {
      _cartItems[index].quantity += 1;
    } else {
      _cartItems.add(CartItemModel(
        id: product.id,
        name: product.name,
        description: product.description,
        price: product.price,
        quantity: 1,
        imageUrl: product.imageUrl,
        restaurantName: product.restaurantName,
        unit: product.unit,
        isVariablePrice: product.isVariablePrice,
      ));
    }
    _safeNotifyListeners();
  }

  void decrementProductQuantity(ProductModel product) {
    final index = _cartItems.indexWhere((item) => item.id == product.id);
    if (index >= 0) {
      if (_cartItems[index].quantity > 1) {
        _cartItems[index].quantity -= 1;
      } else {
        _cartItems.removeAt(index);
      }
      _safeNotifyListeners();
    }
  }

  void removeFromCart(String productId) {
    _cartItems.removeWhere((element) => element.id == productId);
    _safeNotifyListeners();
  }

  void clearCart() {
    _cartItems.clear();
    removeCoupon();
    _safeNotifyListeners();
  }

  void _sortOrders() {
    orders.sort((a, b) {
      final idA = int.tryParse(a['id'].toString()) ?? 0;
      final idB = int.tryParse(b['id'].toString()) ?? 0;
      return idB.compareTo(idA);
    });
  }

  void _upsertOrderInList(Map rawOrder) {
    final orderMap = _normalizeOrderFinancials(rawOrder);
    final newId = orderMap['id'].toString();
    final idx = orders.indexWhere((o) => o['id'].toString() == newId);
    if (idx >= 0) {
      orders[idx] = {
        ...orders[idx],
        ...orderMap,
      };
      orders[idx] = _normalizeOrderFinancials(orders[idx]);
    } else {
      orders.add(orderMap);
    }
    _sortOrders();
  }

  String _normalizePhone(String phone) {
    var clean = phone.trim().replaceAll(RegExp(r'\s+'), '');
    if (clean.startsWith('+967')) clean = clean.substring(4);
    if (clean.startsWith('00967')) clean = clean.substring(5);
    if (clean.startsWith('967')) clean = clean.substring(3);
    if (clean.startsWith('0')) clean = clean.substring(1);
    return clean;
  }

  bool _isOrderRelevantToCurrentCustomer(Map order) {
    final myPhone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
    if (myPhone.isEmpty) return false;
    final orderPhone = _normalizePhone(order['phone']?.toString() ?? '');
    return orderPhone.isNotEmpty && orderPhone == myPhone;
  }

  bool _isOrderRelevantToCurrentCourier(Map order) {
    if (currentCourier == null) return false;
    final myName =
        (currentCourier?['name'] ?? '').toString().trim().toLowerCase();
    final myId = (currentCourier?['id'] ?? '').toString().trim().toLowerCase();
    final assignedName = (order['assigned_courier'] ?? order['driver_name'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    final assignedId =
        (order['courier_id'] ?? '').toString().trim().toLowerCase();

    final matchesMe = (myName.isNotEmpty && assignedName == myName) ||
        (myId.isNotEmpty && assignedId == myId);
    if (matchesMe) return true;

    final status = (order['status'] ?? '').toString().trim();
    if ((status == 'approvedByCustomer' ||
            status == 'waitingCourierApproval' ||
            status == 'waiting_courier_approval') &&
        assignedName.isEmpty &&
        assignedId.isEmpty) {
      return true;
    }

    return false;
  }

  void _notifyForOrderStatusTransition(Map order, {bool isNewInsert = false}) {
    final orderMap = _normalizeOrderFinancials(order);
    final orderId = orderMap['id']?.toString() ?? '';
    if (orderId.isEmpty) return;

    final status = orderMap['status']?.toString().trim() ?? '';
    final deliveryFee = getOrderDeliveryFee(orderMap);
    final productsPrice = getOrderProductsTotal(orderMap);
    final grandTotal = getOrderGrandTotal(orderMap);
    final hasUnpriced = orderHasUnpricedItems(orderMap);
    final assignedCourier =
        (orderMap['assigned_courier'] ?? orderMap['driver_name'] ?? '')
            .toString()
            .trim();

    if (isAdminLoggedIn && currentCourier == null) {
      if (isNewInsert || status == 'waitingForPricing') {
        if (_isRecentOrderEventNotified('admin', orderId, 'new_order')) return;
        addLocalNotification(
          'طلب جديد #$orderId 📦',
          'العميل: ${orderMap['customer_name'] ?? 'عميل'} • الإجمالي: ${grandTotal.toStringAsFixed(0)} ر.ي.',
          type: 'admin_new_order',
          orderId: orderId,
          persistToDb: false,
          showSystemLocal: false,
        );
      } else if (status == 'approvedByCustomer' ||
          status == 'waitingCourierApproval' ||
          status == 'finalPricingApproved') {
        if (_isRecentOrderEventNotified(
            'admin', orderId, 'approved_by_customer')) {
          return;
        }
        addLocalNotification(
          'وافق العميل على تسعير الطلب #$orderId ✅',
          'بانتظار إسناده أو قبول المندوب للتوصيل.',
          type: 'approved_by_customer',
          orderId: orderId,
          persistToDb: false,
          showSystemLocal: false,
        );
      } else if (status == 'rejectedByCourier' || status == 'rejected') {
        if (_isRecentOrderEventNotified('admin', orderId, 'rejected')) return;
        addLocalNotification(
          'رفض المندوب الطلب #$orderId ⚠️',
          'يرجى إعادة تعيين مندوب آخر للطلب.',
          type: 'courier_rejected',
          orderId: orderId,
          persistToDb: false,
          showSystemLocal: false,
        );
      } else if (status == 'delivered') {
        if (_isRecentOrderEventNotified('admin', orderId, 'delivered')) return;
        addLocalNotification(
          'تم تسليم الطلب #$orderId بنجاح 🎉',
          'تم إكمال توصيل الطلب بواسطة ${assignedCourier.isNotEmpty ? assignedCourier : 'المندوب'}.',
          type: 'order_delivered',
          orderId: orderId,
          persistToDb: false,
          showSystemLocal: false,
        );
      } else if (status == 'cancelled' || status == 'cancelledByCustomer') {
        if (_isRecentOrderEventNotified('admin', orderId, 'cancelled')) return;
        addLocalNotification(
          'تم إلغاء الطلب #$orderId 🚫',
          'تم إلغاء الطلب.',
          type: 'order_cancelled',
          orderId: orderId,
          persistToDb: false,
          showSystemLocal: false,
        );
      }
      return;
    }

    if (currentCourier != null) {
      final myName =
          (currentCourier?['name'] ?? '').toString().trim().toLowerCase();
      final myId = (currentCourier?['id'] ?? '').toString().trim().toLowerCase();
      final assignedName =
          (orderMap['assigned_courier'] ?? orderMap['driver_name'] ?? '')
              .toString()
              .trim()
              .toLowerCase();
      final assignedId =
          (orderMap['courier_id'] ?? '').toString().trim().toLowerCase();
      final isAssignedToMe = (myName.isNotEmpty && assignedName == myName) ||
          (myId.isNotEmpty && assignedId == myId);

      if (isAssignedToMe &&
          (status == 'approvedByCustomer' ||
              status == 'waitingCourierApproval' ||
              status == 'acceptedByCourier')) {
        if (_isRecentOrderEventNotified(
            'courier', orderId, 'courier_assigned')) {
          return;
        }
        addLocalNotification(
          'طلب جديد مُسند إليك #$orderId 🛵',
          'العنوان: ${orderMap['address'] ?? 'غير محدد'} • رسوم التوصيل: ${deliveryFee.toStringAsFixed(0)} ر.ي.',
          type: 'courier_assigned',
          orderId: orderId,
          persistToDb: false,
          showSystemLocal: false,
        );
      } else if (isAssignedToMe && status == 'finalPricingApproved') {
        if (_isRecentOrderEventNotified(
            'courier', orderId, 'approved_by_customer')) {
          return;
        }
        addLocalNotification(
          'وافق العميل على السعر النهائي للطلب #$orderId ✅',
          'يمكنك الآن بدء التوصيل فوراً.',
          type: 'approved_by_customer',
          orderId: orderId,
          persistToDb: false,
          showSystemLocal: false,
        );
      } else if (isAssignedToMe &&
          (status == 'cancelled' || status == 'cancelledByCustomer')) {
        if (_isRecentOrderEventNotified('courier', orderId, 'cancelled')) return;
        addLocalNotification(
          'تم إلغاء الطلب #$orderId 🚫',
          'تم إلغاء الطلب المسند إليك.',
          type: 'order_cancelled',
          orderId: orderId,
          persistToDb: false,
          showSystemLocal: false,
        );
      }
      return;
    }

    if (!_isOrderRelevantToCurrentCustomer(orderMap)) return;
    final customerTrackingCode = customerOrderTrackingCode(orderMap);
    final customerOrderLabel = customerTrackingCode.isEmpty
        ? 'طلبك'
        : 'رمز $customerTrackingCode';

    if (status == 'pricingSentToCustomer' ||
        status == 'pricing_sent_to_customer') {
      if (_isRecentOrderEventNotified('customer', orderId, 'pricing_sent')) {
        return;
      }
      addLocalNotification(
        'تم تسعير التوصيل لطلبك ($customerOrderLabel) 💰',
        'رسوم التوصيل: ${deliveryFee.toStringAsFixed(0)} ر.ي • الإجمالي: ${grandTotal.toStringAsFixed(0)} ر.ي. يرجى تأكيد الطلب.',
        type: 'pricing_sent',
        orderId: orderId,
        persistToDb: false,
          showSystemLocal: false,
      );
    } else if (status == 'finalPricingSentToCustomer' ||
        status == 'final_pricing_sent_to_customer') {
      if (_isRecentOrderEventNotified(
          'customer', orderId, 'final_pricing_sent')) {
        return;
      }
      addLocalNotification(
        'تم تحديد السعر النهائي لطلبك ($customerOrderLabel) 🧾',
        'المنتجات: ${productsPrice.toStringAsFixed(0)} ر.ي • التوصيل: ${deliveryFee.toStringAsFixed(0)} ر.ي • الإجمالي: ${grandTotal.toStringAsFixed(0)} ر.ي.',
        type: 'final_pricing_sent',
        orderId: orderId,
        persistToDb: false,
          showSystemLocal: false,
      );
    } else if (status == 'acceptedByCourier' ||
        status == 'accepted' ||
        status == 'assigned') {
      if (_isRecentOrderEventNotified('customer', orderId, 'courier_assigned')) {
        return;
      }
      addLocalNotification(
        'قبل المندوب طلبك ($customerOrderLabel) 🛵',
        hasUnpriced
            ? 'يتجه المندوب الآن لتسعير المنتجات وإبلاغك بالسعر النهائي.'
            : 'المندوب ${assignedCourier.isNotEmpty ? assignedCourier : ''} في طريقه لتجهيز وتوصيل طلبك.',
        type: 'courier_assigned',
        orderId: orderId,
        persistToDb: false,
          showSystemLocal: false,
      );
    } else if (status == 'onTheWay' || status == 'on_the_way') {
      if (_isRecentOrderEventNotified('customer', orderId, 'on_the_way')) return;
      addLocalNotification(
        'المندوب في الطريق إليك لطلبك ($customerOrderLabel) 🚀',
        'طلبك الآن في طريقه إلى موقعك.',
        type: 'on_the_way',
        orderId: orderId,
        persistToDb: false,
          showSystemLocal: false,
      );
    } else if (status == 'arrivedToCustomer' || status == 'arrived') {
      if (_isRecentOrderEventNotified('customer', orderId, 'arrived')) return;
      addLocalNotification(
        'وصل المندوب إلى موقعك لطلبك ($customerOrderLabel) 📍',
        'المندوب بانتظارك لاستلام الطلب.',
        type: 'arrived',
        orderId: orderId,
        persistToDb: false,
          showSystemLocal: false,
      );
    } else if (status == 'delivered') {
      if (_isRecentOrderEventNotified('customer', orderId, 'delivered')) return;
      addLocalNotification(
        'تم تسليم طلبك ($customerOrderLabel) بنجاح ✅',
        'نتمنى لك تجربة موفقة، يسعدنا تقييمك للمندوب والمطعم ⭐.',
        type: 'delivered',
        orderId: orderId,
        persistToDb: false,
          showSystemLocal: false,
      );
    } else if (status == 'cancelled' || status == 'cancelledByCustomer') {
      if (_isRecentOrderEventNotified('customer', orderId, 'cancelled')) return;
      addLocalNotification(
        'تم إلغاء الطلب المرتبط بـ ($customerOrderLabel) 🚫',
        'تم إلغاء الطلب.',
        type: 'cancelled',
        orderId: orderId,
        persistToDb: false,
          showSystemLocal: false,
      );
    }
  }

  void listenToOrdersRealtime() {
    try {
      if (_ordersChannel != null) {
        unawaited(supabase.removeChannel(_ordersChannel!));
      }
      _ordersChannel = supabase
          .channel('public_orders_realtime_channel')
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'orders',
            callback: (payload) {
              if (_isDisposed) return;

              if (payload.eventType == PostgresChangeEvent.delete) {
                final deletedId = payload.oldRecord['id'].toString();
                orders.removeWhere((o) => o['id'].toString() == deletedId);
                unawaited(fetchPopularStats());
                if (isAdminLoggedIn) {
                  unawaited(fetchAdminFinancialReports());
                }
                _safeNotifyListeners();
                return;
              }

              final updatedRecord = _normalizeOrderFinancials(payload.newRecord);
              final isNewInsert = payload.eventType == PostgresChangeEvent.insert;

              final bool shouldIncludeInState = isAdminLoggedIn ||
                  _isOrderRelevantToCurrentCustomer(updatedRecord) ||
                  _isOrderRelevantToCurrentCourier(updatedRecord);

              if (shouldIncludeInState) {
                _upsertOrderInList(updatedRecord);
                _notifyForOrderStatusTransition(
                  updatedRecord,
                  isNewInsert: isNewInsert,
                );
              }

              unawaited(fetchPopularStats());
              if (isAdminLoggedIn) {
                unawaited(fetchAdminFinancialReports());
              }
              _safeNotifyListeners();
            },
          )
          .subscribe();
    } catch (e) {
      debugPrint('خطأ في Realtime الطلبات: $e');
    }
  }

  /// البحث عن طلب أُنشئ بنفس مفتاح عدم التكرار (يمنع الطلب المكرر عند ضياع الرد).
  Future<Map<String, dynamic>?> _findOrderByRequestId(String requestId) async {
    try {
      final row = await supabase
          .from('orders')
          .select()
          .eq('client_request_id', requestId)
          .maybeSingle()
          .timeout(_fastNetworkTimeout);
      return row == null ? null : Map<String, dynamic>.from(row);
    } catch (_) {
      return null;
    }
  }

  Future<String> createOrder({
    required String customerName,
    required String phone,
    required String address,
    String? notes,
    String? itemsDesc,
    List<CartItemModel>? items,
    double? customTotal,
    double? productsTotal,
    String? paymentMethod,
    String? paymentAccount,
    String? category,
    String? restaurantName,
    String? restaurantId,
    bool isHomeProject = false,
    String? homeProjectName,
    double? latitude,
    double? longitude,
    double? pickupLat,
    double? pickupLng,
    double? dropoffLat,
    double? dropoffLng,
  }) async {
    if (_isCreatingOrder) {
      throw Exception('جاري إرسال طلبك بالفعل، يرجى الانتظار...');
    }

    final cleanCustomerName = customerName.trim();
    final cleanPhone = _validateAndNormalizePhone(phone);
    final cleanAddress = address.trim();

    if (cleanCustomerName.length < 2) {
      throw Exception('الرجاء إدخال اسم العميل بشكل صحيح.');
    }
    if (cleanAddress.isEmpty) {
      throw Exception('الرجاء إدخال عنوان التوصيل.');
    }

    // منع استخدام رقم مختلف غير مؤكد بـ OTP إذا كان هناك رقم موثق مسبقاً في الجلسة
    if (_verifiedOtpPhone != null &&
        _verifiedOtpPhone!.isNotEmpty &&
        cleanPhone != _verifiedOtpPhone) {
      throw Exception(
        'رقم الجوال لا يطابق الرقم الموثق بـ OTP. يرجى تأكيد الرقم الجديد عبر OTP أولاً.',
      );
    }

    final itemsToUse = items ?? _cartItems;
    final hasItems = itemsToUse.isNotEmpty;
    // إذا كان الطلب من السلة فالأصناف تُبنى من السلة نفسها، ولا نكرر الوصف
    // الذي أرسلته الشاشة (كان سبب ظهور الأصناف مرتين).
    final cleanDesc = hasItems
        ? (notes ?? '').trim()
        : (notes ?? itemsDesc ?? '').trim();

    if (!hasItems && cleanDesc.isEmpty) {
      throw Exception('الرجاء إضافة منتجات للسلة أو كتابة تفاصيل الطلب.');
    }

    final fingerprint =
        '$cleanPhone|$cleanAddress|$cleanDesc|${itemsToUse.map((i) => '${i.id}:${i.quantity}:${i.price}').join(',')}';
    final now = DateTime.now();
    if (_lastOrderFingerprint == fingerprint &&
        _lastOrderSentAt != null &&
        now.difference(_lastOrderSentAt!).inSeconds < 8) {
      throw Exception('تم إرسال هذا الطلب للتو، يرجى الانتظار قليلاً.');
    }

    _isCreatingOrder = true;
    _lastOrderFingerprint = fingerprint;
    _lastOrderSentAt = now;

    try {
      double subtotal = 0.0;
      final itemLines = <String>[];
      final cartStoreNames = <String>[];
      final normalizedItemsPayload = <Map<String, dynamic>>[];

      bool hasCourierPricedItems = false;
      for (final item in itemsToUse) {
        final itemTotal = item.lineTotal;
        if (item.isVariablePrice) {
          hasCourierPricedItems = true;
        } else {
          subtotal += itemTotal;
        }
        final unitLabel = item.unit.trim().isNotEmpty ? item.unit.trim() : '';
        final itemStoreName = OrderTextUtils.cartItemStoreName(item);
        if (itemStoreName.isNotEmpty && !cartStoreNames.contains(itemStoreName)) {
          cartStoreNames.add(itemStoreName);
        }
        final storePrefix =
            itemStoreName.isNotEmpty ? '[$itemStoreName] ' : '';
        final unitText = unitLabel.isNotEmpty ? ' ($unitLabel)' : '';
        final priceText = item.isVariablePrice
            ? 'السعر يحدده المندوب'
            : '${itemTotal.toStringAsFixed(0)} ر.ي';
        itemLines.add(
          '$storePrefix${item.name}$unitText x${item.quantity} ($priceText)',
        );
        normalizedItemsPayload.add({
          'id': item.id,
          'name': item.name,
          'price': item.isVariablePrice ? 0.0 : item.price,
          'quantity': item.quantity,
          'unit': item.unit,
          'restaurant_name': OrderTextUtils.cartItemStoreName(item),
          'is_variable_price': item.isVariablePrice,
        });
      }

      final hasUnpricedKeyword = cleanDesc.contains('يحدد لاحقاً') ||
          cleanDesc.contains('يحدد لاحقا') ||
          cleanDesc.contains('يُحدد لاحقاً') ||
          cleanDesc.contains('يُحدد لاحقا') ||
          cleanDesc.contains('السعر يحدده المندوب') ||
          cleanDesc.contains('يحدده المندوب');

      final lowerCat = (category ?? '').trim().toLowerCase();
      final isPriceLaterByCategory = !hasItems &&
          !lowerCat.contains('وصل لي') &&
          !lowerCat.contains('وصللي') &&
          const [
            'بقالة',
            'بقاله',
            'سوبر ماركت',
            'صيدلية',
            'صيدليه',
            'أدوية',
            'ادوية',
            'هدايا',
            'إكسسوارات',
            'اكسسوارات',
            'خضروات',
            'خضار',
            'فواكه',
            'طلب خاص',
          ].any((k) => lowerCat.contains(k));

      final bool isCourierPricedRequest = hasCourierPricedItems ||
          (!hasItems && (hasUnpricedKeyword || isPriceLaterByCategory));

      final resolvedOverrideTotal = productsTotal ?? customTotal;
      final double productsAmount = hasItems
          ? (resolvedOverrideTotal != null &&
                  resolvedOverrideTotal > 0 &&
                  !hasCourierPricedItems
              ? resolvedOverrideTotal
              : subtotal)
          : (isCourierPricedRequest
              ? 0.0
              : (resolvedOverrideTotal != null && resolvedOverrideTotal > 0
                  ? resolvedOverrideTotal
                  : subtotal));

      final itemsSummary = <String>[
        if (itemLines.isNotEmpty) itemLines.join(' / '),
        if (cleanDesc.isNotEmpty) cleanDesc,
      ].join(' — ');

      final resolvedProjectName = (homeProjectName ??
              (isHomeProject ? restaurantName : null) ??
              '')
          .trim();
      final explicitStoreName = (restaurantName ?? '').trim();
      final resolvedStoreName = explicitStoreName.isNotEmpty
          ? explicitStoreName
          : (cartStoreNames.isNotEmpty
              ? cartStoreNames.join(' + ')
              : resolvedProjectName);

      // restaurant_id مفتاح خارجي لجدول restaurants، لذلك لا نرسله إلا إذا
      // كان معروفاً بالتأكيد (مطعم واحد فقط في الطلب).
      var resolvedRestaurantId = (restaurantId ?? '').trim();
      if (resolvedRestaurantId.isEmpty && cartStoreNames.length == 1) {
        final wanted = cartStoreNames.first.toLowerCase();
        for (final r in restaurantsList) {
          if ((r['name'] ?? '').toString().trim().toLowerCase() == wanted) {
            resolvedRestaurantId = (r['id'] ?? '').toString().trim();
            break;
          }
        }
      }

      final coordsFromAddress = extractCoordinatesFromAddress(cleanAddress);
      final finalDropoffLat =
          dropoffLat ?? latitude ?? coordsFromAddress?['latitude'];
      final finalDropoffLng =
          dropoffLng ?? longitude ?? coordsFromAddress?['longitude'];

      final resolvedPaymentMethod =
          (paymentMethod != null && paymentMethod.trim().isNotEmpty)
              ? paymentMethod.trim()
              : 'cash';
      final resolvedPaymentAccount =
          (paymentAccount != null && paymentAccount.trim().isNotEmpty)
              ? paymentAccount.trim()
              : '';

      // أعمدة جدول orders الموجودة فعلاً في قاعدة البيانات فقط.
      // إضافة أي عمود غير موجود (مثل dropoff_lat) كانت تُفشل الإدخال فيُعاد
      // الإرسال بحمولة مصغّرة تُسقط اسم المطعم وبقية البيانات.
      final orderPayload = <String, dynamic>{
        'customer_name': cleanCustomerName,
        'phone': cleanPhone,
        'address': cleanAddress,
        'items_description': itemsSummary,
        'items_desc': itemsSummary,
        'notes': cleanDesc,
        'payment_method': resolvedPaymentMethod,
        if (resolvedPaymentAccount.isNotEmpty)
          'payment_account': resolvedPaymentAccount,
        'products_total': productsAmount,
        'delivery_fee': 0.0,
        'total_price': productsAmount,
        'total_amount': productsAmount,
        'status': 'waitingForPricing',
        if (resolvedStoreName.isNotEmpty) 'restaurant_name': resolvedStoreName,
        if (resolvedRestaurantId.isNotEmpty)
          'restaurant_id': resolvedRestaurantId,
      };

      // حقول إضافية يقبلها الخادم الخلفي (Node) فقط، وليست أعمدة في orders.
      final backendExtras = <String, dynamic>{
        if (category != null && category.trim().isNotEmpty)
          'category': category.trim(),
        if (isHomeProject || resolvedProjectName.isNotEmpty)
          'is_home_project': true,
        if (resolvedProjectName.isNotEmpty)
          'home_project_name': resolvedProjectName,
        if (pickupLat != null) 'pickup_lat': pickupLat,
        if (pickupLng != null) 'pickup_lng': pickupLng,
        if (finalDropoffLat != null) 'dropoff_lat': finalDropoffLat,
        if (finalDropoffLng != null) 'dropoff_lng': finalDropoffLng,
      };

      Map<String, dynamic>? createdOrder;

      // مفتاح عدم التكرار (Idempotency): معرّف فريد لهذه المحاولة يُحفظ مع الطلب.
      // إن انقطعت الشبكة بعد نجاح الحفظ فعلاً على الخادم، نبحث بهذا المعرّف
      // ونعيد الطلب نفسه بدل إنشاء طلب مكرر.
      final String clientRequestId =
          '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}-'
          '${math.Random.secure().nextInt(0x7fffffff).toRadixString(36)}';
      bool recoveredExistingOrder = false;

      if (_hasConfiguredBackend) {
        try {
          final backendRes = await _postBackend(
            '/api/orders',
            {
              ...orderPayload,
              ...backendExtras,
              'client_request_id': clientRequestId,
              'items': normalizedItemsPayload,
              'coupon_code': activeCouponCode,
              'discount_amount': couponDiscountAmount,
            },
            timeout: _fastNetworkTimeout,
          );
          if (backendRes['order'] is Map) {
            createdOrder =
                Map<String, dynamic>.from(backendRes['order'] as Map);
          } else if (backendRes['id'] != null) {
            createdOrder = Map<String, dynamic>.from(backendRes);
          }
        } catch (_) {
          // قد يكون الخادم حفظ الطلب فعلاً وضاع الرد: نتحقق قبل أي إدراج آخر.
          createdOrder = await _findOrderByRequestId(clientRequestId);
          if (createdOrder != null) recoveredExistingOrder = true;
        }
      }

      // الإحداثيات المنظمة (أعمدة pickup_lat/pickup_lng/dropoff_lat/dropoff_lng).
      // تُحفظ في أعمدة مستقلة بدل الاعتماد على نص العنوان فقط. إن لم تكن الأعمدة
      // موجودة بعد (لم تُنفَّذ sql/04) نكمل بالمسار القديم دون أي تأثير.
      if (createdOrder == null) {
        final coordColumns = <String, dynamic>{
          // يتطلب تنفيذ sql/05 (العمود client_request_id)؛ إن لم يوجد يُتجاوز بالمسار الاحتياطي.
          'client_request_id': clientRequestId,
          if (pickupLat != null) 'pickup_lat': pickupLat,
          if (pickupLng != null) 'pickup_lng': pickupLng,
          if (finalDropoffLat != null) 'dropoff_lat': finalDropoffLat,
          if (finalDropoffLng != null) 'dropoff_lng': finalDropoffLng,
        };
        if (coordColumns.isNotEmpty) {
          try {
            createdOrder = await supabase
                .from('orders')
                .insert({...orderPayload, ...coordColumns})
                .select()
                .single()
                .timeout(_fastNetworkTimeout);
          } catch (e) {
            debugPrint('إدراج الطلب بأعمدة الإحداثيات تعذر (غالباً الأعمدة غير مضافة): $e');
            // إن كان الإدراج نجح لكن الرد ضاع، أو تعارض المفتاح الفريد: نعيد الطلب الموجود.
            createdOrder = await _findOrderByRequestId(clientRequestId);
            if (createdOrder != null) recoveredExistingOrder = true;
          }
        }
      }

      if (createdOrder == null) {
        try {
          createdOrder = await supabase
              .from('orders')
              .insert(orderPayload)
              .select()
              .single()
              .timeout(_fastNetworkTimeout);
        } catch (_) {
          final minimalPayload = <String, dynamic>{
            'customer_name': cleanCustomerName,
            'phone': cleanPhone,
            'address': cleanAddress,
            'items_description': itemsSummary,
            'items_desc': itemsSummary,
            'notes': cleanDesc,
            'payment_method': resolvedPaymentMethod,
            if (resolvedStoreName.isNotEmpty)
              'restaurant_name': resolvedStoreName,
            'products_total': productsAmount,
            'delivery_fee': 0.0,
            'total_price': productsAmount,
            'status': 'waitingForPricing',
          };
          createdOrder = await supabase
              .from('orders')
              .insert(minimalPayload)
              .select()
              .single()
              .timeout(_fastNetworkTimeout);
        }
      }

      final createdOrderId = createdOrder['id'].toString();
      final intOrderId = int.tryParse(createdOrderId);

      if (itemsToUse.isNotEmpty && intOrderId != null) {
        try {
          final orderItemsRows = itemsToUse.map((item) {
            final safePrice = item.isVariablePrice ? 0.0 : item.price;
            return {
              'order_id': intOrderId,
              'product_name': item.name,
              'quantity': item.quantity,
              'price': safePrice,
              'total_price': safePrice * item.quantity,
            };
          }).toList();
          bool alreadyHasItems = false;
          if (recoveredExistingOrder) {
            final existingItems = await supabase
                .from('order_items')
                .select('id')
                .eq('order_id', intOrderId)
                .limit(1)
                .timeout(_fastNetworkTimeout);
            alreadyHasItems = (existingItems as List).isNotEmpty;
          }
          if (!alreadyHasItems) {
            await supabase
                .from('order_items')
                .insert(orderItemsRows)
                .timeout(_fastNetworkTimeout);
          }
        } catch (e) {
          debugPrint('تعذر إدراج تفاصيل order_items: $e');
        }
      }

      if (activeCouponCode != null && activeCouponCode!.trim().isNotEmpty) {
        unawaited(() async {
          try {
            final cleanCoupon = activeCouponCode!.trim();
            final couponRow = await supabase
                .from('coupons')
                .select('id, used_count')
                .ilike('code', cleanCoupon)
                .maybeSingle()
                .timeout(_fastNetworkTimeout);
            if (couponRow != null && couponRow['id'] != null) {
              final currentUsed =
                  int.tryParse(couponRow['used_count']?.toString() ?? '0') ?? 0;
              await supabase
                  .from('coupons')
                  .update({'used_count': currentUsed + 1})
                  .eq('id', couponRow['id'])
                  .timeout(_fastNetworkTimeout);
            }
          } catch (_) {}
        }());
      }

      if (userProfile == null) {
        userProfile = {
          'phone': cleanPhone,
          'name': cleanCustomerName,
          'address': cleanAddress,
          'city': currentCity,
        };
        _syncNotificationServiceContext();
      } else {
        userProfile = {
          ...userProfile!,
          'phone': cleanPhone,
          'name': (userProfile?['name']?.toString().trim().isNotEmpty == true)
              ? userProfile!['name']
              : cleanCustomerName,
          'address': cleanAddress,
        };
        _syncNotificationServiceContext();
      }
      unawaited(_persistUserSessionToPrefs(userProfile!));

      final prefs = await _getPrefs();
      await prefs.setString('fast_last_order_id', createdOrderId);
      final trackingCode = (createdOrder['tracking_code'] ??
              createdOrder['order_code'] ??
              '')
          .toString()
          .trim()
          .toUpperCase();
      if (RegExp(r'^[A-F0-9]{24}

      _upsertOrderInList(createdOrder);

      if (items == null) {
        clearCart();
      }

      unawaited(fetchPopularStats());
      if (isAdminLoggedIn) {
        unawaited(fetchAdminFinancialReports());
      }
      _safeNotifyListeners();

      final orderPriceLabel = hasCourierPricedItems
          ? 'إجمالي المنتجات ثابتة السعر: ${productsAmount.toStringAsFixed(0)} ر.ي، وتوجد منتجات يحدد المندوب سعرها'
          : (isCourierPricedRequest
              ? 'سيتم تسعير المنتجات من المندوب'
              : 'الإجمالي: ${productsAmount.toStringAsFixed(0)} ر.ي');

      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'admin',
        recipientId: 'all',
        title: 'طلب جديد #$createdOrderId 📦',
        body:
            'العميل: $cleanCustomerName • $orderPriceLabel • العنوان: $cleanAddress.',
        eventType: 'new_order',
        orderId: intOrderId ?? createdOrderId,
      ));

      return createdOrderId;
    } catch (e) {
      debugPrint('خطأ في إنشاء الطلب: $e');
      throw Exception(e.toString().replaceAll('Exception: ', ''));
    } finally {
      _isCreatingOrder = false;
    }
  }

  /// المشرف يحدد رسوم التوصيل (والمندوب إن وُجد).
  Future<void> setOrderDeliveryFee(
    dynamic orderId,
    double deliveryFeeAmount,
    String? assignedCourier,
  ) async {
    final parsedId = int.tryParse(orderId.toString()) ?? orderId;
    final cleanCourier = (assignedCourier ?? '').trim();

    Map<String, dynamic>? existingOrder;
    try {
      final row = await supabase
          .from('orders')
          .select()
          .eq('id', parsedId)
          .maybeSingle()
          .timeout(_fastNetworkTimeout);
      if (row != null) {
        existingOrder = Map<String, dynamic>.from(row);
      }
    } catch (_) {}

    existingOrder ??= orders.firstWhere(
      (o) => o['id'].toString() == orderId.toString(),
      orElse: () => <String, dynamic>{},
    );

    final currentStatus = existingOrder['status']?.toString().trim() ?? '';
    final isCourierPriced = orderHasUnpricedItems(existingOrder);
    final currentProdTotal = getOrderProductsTotal(existingOrder);

    final bool isReassignOnly =
        currentStatus == 'rejectedByCourier' || currentStatus == 'rejected';
    final bool isDirectToCourier = isReassignOnly ||
        currentStatus == 'approvedByCustomer' ||
        currentStatus == 'waitingCourierApproval' ||
        (isCourierPriced && cleanCourier.isNotEmpty);

    final nextStatus = isDirectToCourier
        ? 'approvedByCustomer'
        : 'pricingSentToCustomer';

    final newTotal = currentProdTotal + deliveryFeeAmount;

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/admin/orders/$orderId/pricing',
          {
            'delivery_fee': deliveryFeeAmount,
            'products_total': currentProdTotal,
            'total_price': newTotal,
            'status': nextStatus,
            'assigned_courier': cleanCourier.isNotEmpty ? cleanCourier : null,
          },
          timeout: _fastNetworkTimeout,
        );
      } catch (_) {}
    }

    final resolvedCourierId = cleanCourier.isNotEmpty
        ? await _resolveCanonicalCourierIdAsync(cleanCourier)
        : '';

    final updateMap = <String, dynamic>{
      'delivery_fee': deliveryFeeAmount,
      'products_total': currentProdTotal,
      'total_price': newTotal,
      'total_amount': newTotal,
      'status': nextStatus,
      if (cleanCourier.isNotEmpty) 'assigned_courier': cleanCourier,
      if (resolvedCourierId.isNotEmpty) 'courier_id': resolvedCourierId,
    };

    try {
      await supabase
          .from('orders')
          .update(updateMap)
          .eq('id', parsedId)
          .timeout(_fastNetworkTimeout);
    } catch (_) {
      await supabase
          .from('orders')
          .update({
            'delivery_fee': deliveryFeeAmount,
            'total_price': newTotal,
            'status': nextStatus,
            if (cleanCourier.isNotEmpty) 'assigned_courier': cleanCourier,
          })
          .eq('id', parsedId)
          .timeout(_fastNetworkTimeout);
    }

    final updatedOrder = <String, dynamic>{
      ...existingOrder,
      ...updateMap,
      'id': parsedId,
    };
    _upsertOrderInList(updatedOrder);
    _safeNotifyListeners();

    final custPhone = _normalizePhone(updatedOrder['phone']?.toString() ?? '');
    if (custPhone.isNotEmpty && !isCourierPriced) {
      final bodyText = isReassignOnly
          ? 'تم تعيين مندوب جديد ($cleanCourier) لتوصيل طلبك #$orderId.'
          : 'تم تحديد رسوم التوصيل (${deliveryFeeAmount.toStringAsFixed(0)} ر.ي) • الإجمالي: ${newTotal.toStringAsFixed(0)} ر.ي. يرجى تأكيد الطلب.';

      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'customer',
        recipientId: custPhone,
        title: isReassignOnly
            ? 'تم تعيين مندوب جديد لطلبك #$orderId 🛵'
            : 'تم تسعير توصيل طلبك #$orderId 💰',
        body: bodyText,
        eventType: isReassignOnly ? 'courier_reassigned' : 'pricing_sent',
        orderId: parsedId,
      ));
    }

    if (cleanCourier.isNotEmpty && nextStatus == 'approvedByCustomer') {
      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'courier',
        recipientId:
            resolvedCourierId.isNotEmpty ? resolvedCourierId : cleanCourier,
        title: isCourierPriced
            ? 'طلب جديد للتسعير والتوصيل #$orderId 🛵'
            : 'طلب جديد مُسند إليك #$orderId 🛵',
        body: isCourierPriced
            ? 'يرجى تحديد سعر المنتجات وإرساله للعميل • رسوم التوصيل: ${deliveryFeeAmount.toStringAsFixed(0)} ر.ي.'
            : 'العنوان: ${updatedOrder['address'] ?? 'غير محدد'} • رسوم التوصيل: ${deliveryFeeAmount.toStringAsFixed(0)} ر.ي.',
        eventType: 'courier_assigned',
        orderId: parsedId,
      ));
    }
  }

  /// إسناد الطلب مباشرة لمندوب مع الإبقاء على رسوم التوصيل الحالية
  Future<void> assignOrderToCourier(
    dynamic orderId,
    String courierName, {
    double? deliveryFeeAmount,
  }) async {
    final idx = orders.indexWhere((o) => o['id'].toString() == orderId.toString());
    final existingFee = deliveryFeeAmount ??
        (idx >= 0 ? getOrderDeliveryFee(orders[idx]) : 0.0);
    await setOrderDeliveryFee(orderId, existingFee, courierName);
  }

  /// المندوب يحدد سعر غير المسعّر ويُجمع (المسعّر + غير المسعّر + التوصيل) مرة واحدة للإجمالي
  Future<void> setFinalOrderPricingByCourier(
    dynamic orderId,
    double productsPrice,
    double deliveryFeeAmount, {
    double? variableItemsPrice,
  }) async {
    final parsedId = int.tryParse(orderId.toString()) ?? orderId;
    final idx = orders.indexWhere((o) => o['id'].toString() == orderId.toString());
    Map<String, dynamic> targetOrder = idx >= 0
        ? Map<String, dynamic>.from(orders[idx])
        : <String, dynamic>{'id': parsedId};

    if (idx < 0) {
      try {
        final row = await supabase
            .from('orders')
            .select()
            .eq('id', parsedId)
            .maybeSingle()
            .timeout(_fastNetworkTimeout);
        if (row != null) {
          targetOrder = Map<String, dynamic>.from(row);
        }
      } catch (_) {}
    }

    final existingPricedProducts = getOrderProductsTotal(targetOrder);
    final combinedProductsTotal =
        (existingPricedProducts > 0 && productsPrice < existingPricedProducts)
            ? (existingPricedProducts + productsPrice)
            : productsPrice;
    final resolvedDeliveryFee =
        deliveryFeeAmount > 0 ? deliveryFeeAmount : getOrderDeliveryFee(targetOrder);
    final total = combinedProductsTotal + resolvedDeliveryFee;

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/courier/orders/$orderId/final-pricing',
          {
            'products_price': combinedProductsTotal,
            'products_total': combinedProductsTotal,
            'delivery_fee': resolvedDeliveryFee,
            'total_price': total,
            'status': 'finalPricingSentToCustomer',
          },
          timeout: _fastNetworkTimeout,
        );
      } catch (_) {}
    }

    // ملاحظة: عمود items_price غير موجود في جدول orders، وإرساله كان يفشل
    // التحديث بالكامل ويسقط على تحديث احتياطي لا يحفظ products_total،
    // فتبقى أسعار المنتجات القديمة ظاهرة في شاشات العميل والمشرف.
    final payload = <String, dynamic>{
      'products_total': combinedProductsTotal,
      'delivery_fee': resolvedDeliveryFee,
      'total_price': total,
      'total_amount': total,
      'status': 'finalPricingSentToCustomer',
    };
    final extendedPayload = <String, dynamic>{
      ...payload,
      if (variableItemsPrice != null) 'variable_items_price': variableItemsPrice,
      'courier_priced_at': DateTime.now().toUtc().toIso8601String(),
    };

    try {
      await supabase
          .from('orders')
          .update(extendedPayload)
          .eq('id', parsedId)
          .timeout(_fastNetworkTimeout);
    } catch (_) {
      // احتياطي: نفس الحقول الأساسية بدون الأعمدة الإضافية، مع حفظ products_total.
      await supabase
          .from('orders')
          .update(payload)
          .eq('id', parsedId)
          .timeout(_fastNetworkTimeout);
    }

    targetOrder = _normalizeOrderFinancials({
      ...targetOrder,
      ...extendedPayload,
      'id': parsedId,
    });
    _upsertOrderInList(targetOrder);
    _safeNotifyListeners();

    final custPhone = _normalizePhone(targetOrder['phone']?.toString() ?? '');
    if (custPhone.isNotEmpty) {
      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'customer',
        recipientId: custPhone,
        title: 'تم تحديد السعر النهائي لطلبك #$orderId 🧾',
        body:
            'المنتجات: ${combinedProductsTotal.toStringAsFixed(0)} ر.ي • رسوم التوصيل: ${resolvedDeliveryFee.toStringAsFixed(0)} ر.ي • الإجمالي: ${total.toStringAsFixed(0)} ر.ي. يرجى الموافقة على الطلب.',
        eventType: 'final_pricing_sent',
        orderId: parsedId,
      ));
    }
  }

  Future<void> courierSubmitProductsPrice(
    dynamic positionalOrderId,
    double? positionalProductsPrice, {
    dynamic orderId,
    double? productsPrice,
    double? fixedProductsPrice,
    double? deliveryFeeAmount,
  }) async {
    final resolvedOrderId = orderId ?? positionalOrderId;
    final unpricedInput = productsPrice ?? positionalProductsPrice ?? 0.0;
    if (resolvedOrderId == null) {
      throw Exception('رقم الطلب غير محدد.');
    }
    final idx = orders
        .indexWhere((o) => o['id'].toString() == resolvedOrderId.toString());
    final existing = idx >= 0 ? orders[idx] : <String, dynamic>{};
    final existingFixed = fixedProductsPrice ?? getOrderProductsTotal(existing);
    final combinedProductsPrice =
        (fixedProductsPrice != null)
            ? (existingFixed + unpricedInput)
            : (existingFixed > 0 && unpricedInput != existingFixed
                ? (existingFixed + unpricedInput)
                : unpricedInput);
    final fee = deliveryFeeAmount ?? getOrderDeliveryFee(existing);
    await setFinalOrderPricingByCourier(
      resolvedOrderId,
      combinedProductsPrice,
      fee,
      variableItemsPrice: unpricedInput,
    );
  }

  Future<void> approveOrderPricingByCustomer(dynamic orderId) async {
    final parsedId = int.tryParse(orderId.toString()) ?? orderId;
    final idx = orders.indexWhere((o) => o['id'].toString() == orderId.toString());
    final existing = idx >= 0 ? orders[idx] : <String, dynamic>{};
    final currentStatus = (existing['status'] ?? '').toString().trim();
    final assignedCourier =
        (existing['assigned_courier'] ?? existing['driver_name'] ?? '')
            .toString()
            .trim();

    final bool isFinalPricingApproval =
        currentStatus == 'finalPricingSentToCustomer' ||
            currentStatus == 'final_pricing_sent_to_customer';

    final String nextStatus = isFinalPricingApproval
        ? 'finalPricingApproved'
        : 'approvedByCustomer';

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/customer/orders/$orderId/approve',
          {
            'status': nextStatus,
          },
          timeout: _fastNetworkTimeout,
        );
      } catch (_) {}
    }

    await supabase
        .from('orders')
        .update({'status': nextStatus})
        .eq('id', parsedId)
        .timeout(_fastNetworkTimeout);

    if (idx >= 0) {
      orders[idx] = _normalizeOrderFinancials({
        ...orders[idx],
        'status': nextStatus,
      });
    }
    _safeNotifyListeners();

    unawaited(_dispatchUnifiedPushEvent(
      recipientType: 'admin',
      recipientId: 'all',
      title: isFinalPricingApproval
          ? 'وافق العميل على السعر النهائي للطلب #$orderId ✅'
          : 'وافق العميل على تسعير الطلب #$orderId ✅',
      body: assignedCourier.isNotEmpty
          ? 'المندوب المعين: $assignedCourier.'
          : 'بانتظار إسناد الطلب للمندوب.',
      eventType: 'approved_by_customer',
      orderId: parsedId,
    ));

    if (assignedCourier.isNotEmpty) {
      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'courier',
        recipientId: assignedCourier,
        title: isFinalPricingApproval
            ? 'وافق العميل على السعر النهائي #$orderId ✅'
            : 'طلب جاهز للتوصيل #$orderId 🛵',
        body: isFinalPricingApproval
            ? 'ابدأ الآن بتوصيل الطلب إلى العميل • العنوان: ${existing['address'] ?? 'غير محدد'}.'
            : 'وافق العميل على التسعير • العنوان: ${existing['address'] ?? 'غير محدد'}.',
        eventType: isFinalPricingApproval
            ? 'approved_by_customer'
            : 'courier_assigned',
        orderId: parsedId,
      ));
    }
  }

  Future<void> customerApprovePricing(dynamic orderId) =>
      approveOrderPricingByCustomer(orderId);

  Future<void> customerConfirmOrder(dynamic orderId) =>
      approveOrderPricingByCustomer(orderId);

  Future<void> rejectOrderPricingByCustomer(dynamic orderId) async {
    final parsedId = int.tryParse(orderId.toString()) ?? orderId;
    final idx = orders.indexWhere((o) => o['id'].toString() == orderId.toString());
    final existing = idx >= 0 ? orders[idx] : <String, dynamic>{};
    final assignedCourier =
        (existing['assigned_courier'] ?? existing['driver_name'] ?? '')
            .toString()
            .trim();

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/customer/orders/$orderId/cancel',
          {
            'status': 'cancelled',
          },
          timeout: _fastNetworkTimeout,
        );
      } catch (_) {}
    }

    await supabase
        .from('orders')
        .update({'status': 'cancelled'})
        .eq('id', parsedId)
        .timeout(_fastNetworkTimeout);

    if (idx >= 0) {
      orders[idx] = _normalizeOrderFinancials({
        ...orders[idx],
        'status': 'cancelled',
      });
    }
    _safeNotifyListeners();

    unawaited(_dispatchUnifiedPushEvent(
      recipientType: 'admin',
      recipientId: 'all',
      title: 'رفض/ألغى العميل الطلب #$orderId 🚫',
      body: 'تم إلغاء الطلب من قِبل العميل.',
      eventType: 'order_cancelled',
      orderId: parsedId,
    ));

    if (assignedCourier.isNotEmpty) {
      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'courier',
        recipientId: assignedCourier,
        title: 'تم إلغاء الطلب #$orderId 🚫',
        body: 'قام العميل بإلغاء الطلب.',
        eventType: 'order_cancelled',
        orderId: parsedId,
      ));
    }
  }

  Future<void> customerCancelOrder(dynamic orderId) =>
      rejectOrderPricingByCustomer(orderId);

  Future<void> acceptOrderByCourier(dynamic orderId, String courierName) async {
    final parsedId = int.tryParse(orderId.toString()) ?? orderId;
    final cleanCourier = courierName.trim();
    final idx = orders.indexWhere((o) => o['id'].toString() == orderId.toString());
    final existing = idx >= 0 ? orders[idx] : <String, dynamic>{};

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/courier/orders/$orderId/accept',
          {
            'courier_name': cleanCourier,
            'status': 'acceptedByCourier',
          },
          timeout: _fastNetworkTimeout,
        );
      } catch (_) {}
    }

    final courierId = (currentCourier?['id'] ?? '').toString().trim();
    final payload = <String, dynamic>{
      'status': 'acceptedByCourier',
      'assigned_courier': cleanCourier,
      'driver_name': cleanCourier,
      if (courierId.isNotEmpty) 'courier_id': courierId,
    };

    try {
      await supabase
          .from('orders')
          .update(payload)
          .eq('id', parsedId)
          .timeout(_fastNetworkTimeout);
    } catch (_) {
      await supabase
          .from('orders')
          .update({
            'status': 'acceptedByCourier',
            'assigned_courier': cleanCourier,
          })
          .eq('id', parsedId)
          .timeout(_fastNetworkTimeout);
    }

    if (idx >= 0) {
      orders[idx] = _normalizeOrderFinancials({
        ...orders[idx],
        ...payload,
      });
    }
    _safeNotifyListeners();

    final custPhone = _normalizePhone(existing['phone']?.toString() ?? '');
    if (custPhone.isNotEmpty) {
      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'customer',
        recipientId: custPhone,
        title: 'قبل المندوب طلبك #$orderId 🛵',
        body: 'المندوب $cleanCourier في طريقه لتجهيز وتوصيل طلبك.',
        eventType: 'courier_assigned',
        orderId: parsedId,
      ));
    }

    unawaited(_dispatchUnifiedPushEvent(
      recipientType: 'admin',
      recipientId: 'all',
      title: 'قبل المندوب $cleanCourier الطلب #$orderId ✅',
      body: 'بدأ المندوب العمل على الطلب.',
      eventType: 'courier_accepted',
      orderId: parsedId,
    ));
  }

  Future<void> rejectOrderByCourier(dynamic orderId, String courierName) async {
    final parsedId = int.tryParse(orderId.toString()) ?? orderId;
    final cleanCourier = courierName.trim();

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/courier/orders/$orderId/reject',
          {
            'courier_name': cleanCourier,
            'status': 'rejectedByCourier',
          },
          timeout: _fastNetworkTimeout,
        );
      } catch (_) {}
    }

    await supabase
        .from('orders')
        .update({
          'status': 'rejectedByCourier',
          'assigned_courier': null,
          'courier_id': null,
        })
        .eq('id', parsedId)
        .timeout(_fastNetworkTimeout);

    final idx = orders.indexWhere((o) => o['id'].toString() == orderId.toString());
    if (idx >= 0) {
      orders[idx] = _normalizeOrderFinancials({
        ...orders[idx],
        'status': 'rejectedByCourier',
        'assigned_courier': null,
        'courier_id': null,
      });
    }
    _safeNotifyListeners();

    unawaited(_dispatchUnifiedPushEvent(
      recipientType: 'admin',
      recipientId: 'all',
      title: 'رفض المندوب $cleanCourier الطلب #$orderId ⚠️',
      body: 'يرجى إعادة إسناد الطلب لمندوب آخر.',
      eventType: 'courier_rejected',
      orderId: parsedId,
    ));
  }

  /// استجابة المندوب للطلب (قبول أو رفض) مع توافق التسميات
  Future<void> courierRespondToOrder(
    dynamic orderId,
    bool accepted, [
    String? courierName,
  ]) async {
    final resolvedCourier = (courierName != null && courierName.trim().isNotEmpty)
        ? courierName.trim()
        : (currentCourier?['name'] ?? '').toString().trim();
    if (accepted) {
      await acceptOrderByCourier(orderId, resolvedCourier);
    } else {
      await rejectOrderByCourier(orderId, resolvedCourier);
    }
  }

  /// تحديث وصول المندوب إلى موقع العميل
  Future<void> courierUpdateArrival(dynamic orderId) async {
    await updateOrderStatus(orderId, 'arrivedToCustomer');
  }

  /// تأكيد تسليم الطلب بنجاح
  Future<void> markOrderDelivered(dynamic orderId) async {
    await updateOrderStatus(orderId, 'delivered');
  }

  Future<void> updateOrderStatus(dynamic orderId, String newStatus) async {
    final parsedId = int.tryParse(orderId.toString()) ?? orderId;
    final cleanStatus = newStatus.trim();
    final idx = orders.indexWhere((o) => o['id'].toString() == orderId.toString());
    final existing = idx >= 0 ? orders[idx] : <String, dynamic>{};

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/orders/$orderId/status',
          {
            'status': cleanStatus,
          },
          timeout: _fastNetworkTimeout,
        );
      } catch (_) {}
    }

    await supabase
        .from('orders')
        .update({'status': cleanStatus})
        .eq('id', parsedId)
        .timeout(_fastNetworkTimeout);

    if (idx >= 0) {
      orders[idx] = _normalizeOrderFinancials({
        ...orders[idx],
        'status': cleanStatus,
      });
    }
    if (isAdminLoggedIn) {
      unawaited(fetchAdminFinancialReports());
    }
    _safeNotifyListeners();

    final custPhone = _normalizePhone(existing['phone']?.toString() ?? '');
    if (custPhone.isNotEmpty) {
      String? title;
      String? body;
      String eventType = cleanStatus;

      if (cleanStatus == 'onTheWay' || cleanStatus == 'on_the_way') {
        title = 'المندوب في الطريق إليك #$orderId 🚀';
        body = 'طلبك الآن في طريقه إلى موقعك.';
        eventType = 'on_the_way';
      } else if (cleanStatus == 'arrivedToCustomer' ||
          cleanStatus == 'arrived') {
        title = 'وصل المندوب إلى موقعك #$orderId 📍';
        body = 'المندوب بانتظارك لاستلام الطلب.';
        eventType = 'arrived';
      } else if (cleanStatus == 'delivered') {
        title = 'تم تسليم طلبك #$orderId بنجاح ✅';
        body = 'نتمنى لك تجربة موفقة، يسعدنا تقييمك للمندوب والمطعم ⭐.';
        eventType = 'delivered';
      } else if (cleanStatus == 'cancelled' ||
          cleanStatus == 'cancelledByCustomer') {
        title = 'تم إلغاء الطلب #$orderId 🚫';
        body = 'تم إلغاء الطلب.';
        eventType = 'cancelled';
      }

      if (title != null && body != null) {
        unawaited(_dispatchUnifiedPushEvent(
          recipientType: 'customer',
          recipientId: custPhone,
          title: title,
          body: body,
          eventType: eventType,
          orderId: parsedId,
        ));
      }
    }

    if (cleanStatus == 'delivered') {
      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'admin',
        recipientId: 'all',
        title: 'تم تسليم الطلب #$orderId بنجاح 🎉',
        body: 'تم إكمال توصيل الطلب.',
        eventType: 'order_delivered',
        orderId: parsedId,
      ));
    }
  }

  List<ProductModel> _products = [];
  List<ProductModel> get products => List.unmodifiable(_products);

  Future<void> fetchProductsFromSupabase() async {
    try {
      final response = await supabase
          .from('products')
          .select()
          .timeout(_fastNetworkTimeout);
      final listData = List<dynamic>.from(response);

      unawaited(_localStorage.cacheProducts(listData));

      _products = listData.map((p) {
        final pMap = Map<String, dynamic>.from(p);
        final rawCat =
            (pMap['category'] ?? pMap['section'] ?? 'المطاعم').toString().trim();
        final normalizedCat =
            (rawCat == 'المشاريع المنزلية' || rawCat == 'home_projects')
                ? 'مشاريع منزلية'
                : rawCat;
        final rawStore = (pMap['restaurant_name'] ??
                pMap['restaurantName'] ??
                pMap['store_name'] ??
                pMap['project_name'] ??
                '')
            .toString()
            .trim();
        final resolvedStore = rawStore.isNotEmpty ? rawStore : 'متجر عام';
        final rawSubCat = (pMap['sub_category'] ??
                pMap['subCategory'] ??
                pMap['section_name'] ??
                pMap['food_type'] ??
                '')
            .toString()
            .trim();
        final rawImg = _extractLogoUrl(pMap).isNotEmpty
            ? _extractLogoUrl(pMap)
            : _resolveFallbackLogoForName(resolvedStore);

        final isVarPrice =
            parseBoolValue(pMap['is_variable_price'], fallback: false) ||
                parseBoolValue(pMap['isVariablePrice'], fallback: false);

        return ProductModel(
          id: pMap['id'].toString(),
          name: (pMap['name'] ?? '').toString().trim(),
          description: (pMap['description'] ?? '').toString().trim(),
          restaurantName: resolvedStore,
          price: double.tryParse(pMap['price']?.toString() ?? '') ?? 0.0,
          category: normalizedCat,
          subCategory: rawSubCat,
          available: parseBoolValue(pMap['available'], fallback: true),
          imageUrl: rawImg,
          unit: (pMap['unit'] ?? 'حبة').toString().trim(),
          isVariablePrice: isVarPrice,
        );
      }).toList();

      _products.sort(
          (a, b) => getProductOrderScore(b).compareTo(getProductOrderScore(a)));
      _invalidateCatalogCaches();

      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في جلب المنتجات من السحابة، جاري جلب المحلي: $e');
      final cached = await _localStorage.getCachedProducts();
      if (cached.isNotEmpty) {
        _products = cached;
        _products.sort((a, b) =>
            getProductOrderScore(b).compareTo(getProductOrderScore(a)));
        _invalidateCatalogCaches();
        _safeNotifyListeners();
      }
    }
  }

  /// إضافة منتج جديد (تستدعي addProductToSupabase مباشرة)
  Future<void> addProduct(ProductModel product) =>
      addProductToSupabase(product);

  Future<void> addProductToSupabase(ProductModel product) async {
    final cleanCat = (product.category == 'المشاريع المنزلية')
        ? 'مشاريع منزلية'
        : product.category;
    final cleanSubCat = product.subCategory.trim();

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/admin/products',
          {
            'name': product.name.trim(),
            'description': product.description.trim(),
            'restaurant_name': product.restaurantName.trim(),
            'price': product.isVariablePrice ? 0.0 : product.price,
            'category': cleanCat.trim(),
            'sub_category': cleanSubCat,
            'available': product.available,
            'image_url': product.imageUrl.trim(),
            'unit': product.unit.trim().isNotEmpty ? product.unit.trim() : 'حبة',
            'is_variable_price': product.isVariablePrice,
          },
          timeout: _fastNetworkTimeout,
        );
        await fetchProductsFromSupabase();
        return;
      } catch (_) {}
    }

    final basePayload = <String, dynamic>{
      'name': product.name.trim(),
      'description': product.description.trim(),
      'restaurant_name': product.restaurantName.trim(),
      'price': product.isVariablePrice ? 0.0 : product.price,
      'category': cleanCat.trim(),
      'sub_category': cleanSubCat,
      'available': product.available,
      'image_url': product.imageUrl.trim(),
      'unit': product.unit.trim().isNotEmpty ? product.unit.trim() : 'حبة',
      'is_variable_price': product.isVariablePrice,
    };

    try {
      await supabase
          .from('products')
          .insert(basePayload)
          .timeout(_fastNetworkTimeout);
    } catch (_) {
      final fallbackPayload = Map<String, dynamic>.from(basePayload)
        ..remove('unit')
        ..remove('is_variable_price');
      try {
        await supabase
            .from('products')
            .insert(fallbackPayload)
            .timeout(_fastNetworkTimeout);
      } catch (__) {
        fallbackPayload.remove('sub_category');
        await supabase
            .from('products')
            .insert(fallbackPayload)
            .timeout(_fastNetworkTimeout);
      }
    }
    await fetchProductsFromSupabase();
  }

  /// تحديث منتج حالي (تستدعي updateProductInSupabase مباشرة)
  Future<void> updateProduct(ProductModel product) =>
      updateProductInSupabase(product);

  Future<void> updateProductInSupabase(ProductModel product) async {
    final intId = int.tryParse(product.id);
    final cleanCat = (product.category == 'المشاريع المنزلية')
        ? 'مشاريع منزلية'
        : product.category;
    final cleanSubCat = product.subCategory.trim();

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/admin/products/${Uri.encodeComponent(product.id)}/update',
          {
            'name': product.name.trim(),
            'description': product.description.trim(),
            'restaurant_name': product.restaurantName.trim(),
            'price': product.isVariablePrice ? 0.0 : product.price,
            'category': cleanCat.trim(),
            'sub_category': cleanSubCat,
            'available': product.available,
            'image_url': product.imageUrl.trim(),
            'unit': product.unit.trim().isNotEmpty ? product.unit.trim() : 'حبة',
            'is_variable_price': product.isVariablePrice,
          },
          timeout: _fastNetworkTimeout,
        );
        await fetchProductsFromSupabase();
        return;
      } catch (_) {}
    }

    final payload = <String, dynamic>{
      'name': product.name.trim(),
      'description': product.description.trim(),
      'restaurant_name': product.restaurantName.trim(),
      'price': product.isVariablePrice ? 0.0 : product.price,
      'category': cleanCat.trim(),
      'sub_category': cleanSubCat,
      'available': product.available,
      'image_url': product.imageUrl.trim(),
      'unit': product.unit.trim().isNotEmpty ? product.unit.trim() : 'حبة',
      'is_variable_price': product.isVariablePrice,
    };

    try {
      if (intId != null) {
        await supabase
            .from('products')
            .update(payload)
            .eq('id', intId)
            .timeout(_fastNetworkTimeout);
      } else {
        await supabase
            .from('products')
            .update(payload)
            .eq('id', product.id)
            .timeout(_fastNetworkTimeout);
      }
    } catch (_) {
      final fallbackPayload = Map<String, dynamic>.from(payload)
        ..remove('unit')
        ..remove('is_variable_price');
      try {
        if (intId != null) {
          await supabase
              .from('products')
              .update(fallbackPayload)
              .eq('id', intId)
              .timeout(_fastNetworkTimeout);
        } else {
          await supabase
              .from('products')
              .update(fallbackPayload)
              .eq('id', product.id)
              .timeout(_fastNetworkTimeout);
        }
      } catch (__) {
        fallbackPayload.remove('sub_category');
        if (intId != null) {
          await supabase
              .from('products')
              .update(fallbackPayload)
              .eq('id', intId)
              .timeout(_fastNetworkTimeout);
        } else {
          await supabase
              .from('products')
              .update(fallbackPayload)
              .eq('id', product.id)
              .timeout(_fastNetworkTimeout);
        }
      }
    }
    await fetchProductsFromSupabase();
  }

  Future<void> deleteProductFromSupabase(String id) async {
    final intId = int.tryParse(id);

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/admin/products/${Uri.encodeComponent(id)}/delete',
          {},
          timeout: _fastNetworkTimeout,
        );
        await fetchProductsFromSupabase();
        return;
      } catch (_) {}
    }

    if (intId != null) {
      await supabase
          .from('products')
          .delete()
          .eq('id', intId)
          .timeout(_fastNetworkTimeout);
    } else {
      await supabase
          .from('products')
          .delete()
          .eq('id', id)
          .timeout(_fastNetworkTimeout);
    }
    await fetchProductsFromSupabase();
  }

  /// إضافة أو تحديث منتج حسب وجوده مسبقاً في قاعدة البيانات أو القائمة المحلية
  Future<void> upsertProduct(ProductModel product) async {
    final cleanId = product.id.trim();
    final intId = int.tryParse(cleanId);

    bool existsInDb = false;
    if (cleanId.isNotEmpty) {
      try {
        final existing = await supabase
            .from('products')
            .select('id')
            .eq('id', intId ?? cleanId)
            .maybeSingle()
            .timeout(_fastNetworkTimeout);
        existsInDb = existing != null;
      } catch (_) {
        existsInDb = _products.any((p) => p.id.trim() == cleanId);
      }
    }

    if (existsInDb) {
      await updateProductInSupabase(product);
    } else {
      await addProductToSupabase(product);
    }
  }

  /// حذف منتج من قاعدة البيانات وتحديث الحالة
  Future<void> removeProduct(String productId) async {
    await deleteProductFromSupabase(productId);
  }

  // =========================================================================
  // نظام الإشعارات الموحد والمنع التام للتكرار والفصل بين الأدوار
  // =========================================================================

  List<Map<String, dynamic>> notifications = [];

  int get unreadNotificationsCount =>
      notifications.where((n) => n['is_read'] != true).length;

  void _registerSeenNotificationKey(String key) {
    if (_seenNotificationKeys.contains(key)) return;
    _seenNotificationKeys.add(key);
    _seenNotificationOrder.add(key);
    while (_seenNotificationOrder.length > 400) {
      final oldest = _seenNotificationOrder.removeAt(0);
      _seenNotificationKeys.remove(oldest);
    }
  }

  String _currentRecipientRole() {
    if (isAdminLoggedIn && currentCourier == null) return 'admin';
    if (currentCourier != null) return 'courier';
    return 'customer';
  }

  String _currentRecipientId() {
    if (isAdminLoggedIn && currentCourier == null) {
      final adminId = _activeAdminRowId?.toString().trim() ?? '';
      return adminId.isNotEmpty ? adminId : 'all';
    }
    if (currentCourier != null) {
      final id = currentCourier?['id']?.toString().trim() ?? '';
      if (id.isNotEmpty) return id;
      return currentCourier?['name']?.toString().trim() ?? '';
    }
    return _normalizePhone(userProfile?['phone']?.toString() ?? '');
  }

  String _notificationsPrefsKeyForCurrentRole() {
    final role = _currentRecipientRole();
    final recipientId = _currentRecipientId().trim();
    if (recipientId.isEmpty) {
      return 'fast_notifications_${role}_guest';
    }
    return 'fast_notifications_${role}_$recipientId';
  }

  Future<void> _persistNotificationsToPrefs() async {
    try {
      final prefs = await _getPrefs();
      final key = _notificationsPrefsKeyForCurrentRole();
      final trimmed = notifications.take(80).toList();
      await prefs.setString(key, jsonEncode(trimmed));
    } catch (e) {
      debugPrint('تعذر حفظ الإشعارات محلياً: $e');
    }
  }

  Future<void> _loadSavedNotificationsForCurrentRole() async {
    try {
      final prefs = await _getPrefs();
      final key = _notificationsPrefsKeyForCurrentRole();
      final raw = prefs.getString(key);
      if (raw == null || raw.isEmpty) {
        notifications = [];
        _safeNotifyListeners();
        return;
      }
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        final loaded = <Map<String, dynamic>>[];
        for (final item in decoded) {
          if (item is Map) {
            final mapItem = Map<String, dynamic>.from(item);
            loaded.add(mapItem);
            final idStr = mapItem['id']?.toString() ?? '';
            if (idStr.isNotEmpty) {
              _registerSeenNotificationKey('notif_id_$idStr');
            }
          }
        }
        notifications = loaded;
        _safeNotifyListeners();
      }
    } catch (e) {
      debugPrint('تعذر تحميل الإشعارات المحفوظة: $e');
    }
  }

  String _buildNotificationDedupeKey({
    String? id,
    required String title,
    required String body,
    required String type,
    String? orderId,
    String? createdAt,
  }) {
    final cleanOrderId = (orderId ?? '').trim();
    final eventGroup = _canonicalEventGroup(type);
    if (cleanOrderId.isNotEmpty && eventGroup != 'chat_message') {
      return 'order_event|$cleanOrderId|$eventGroup';
    }
    final cleanId = (id ?? '').trim();
    if (cleanId.isNotEmpty && !cleanId.startsWith('17')) {
      return 'id|$cleanId';
    }
    final timeBucket =
        (createdAt != null && createdAt.length >= 16) ? createdAt.substring(0, 16) : '';
    return 'msg|$cleanOrderId|$type|${title.trim()}|${body.trim()}|$timeBucket';
  }

  void _addNotificationToFeed({
    required String id,
    required String title,
    required String body,
    required String type,
    String? orderId,
    required bool isRead,
    required String createdAt,
    bool showSystemLocal = false,
  }) {
    final eventGroup = _canonicalEventGroup(type);
    final cleanOrderId = (orderId ?? '').trim();
    final idKey = id.trim().isNotEmpty ? 'notif_id_${id.trim()}' : '';
    final dedupeKey = _buildNotificationDedupeKey(
      id: id,
      title: title,
      body: body,
      type: type,
      orderId: orderId,
      createdAt: createdAt,
    );

    if ((idKey.isNotEmpty && _seenNotificationKeys.contains(idKey)) ||
        _seenNotificationKeys.contains(dedupeKey)) {
      return;
    }

    final existingIdx = notifications.indexWhere((n) {
      if (id.trim().isNotEmpty && n['id']?.toString().trim() == id.trim()) {
        return true;
      }
      final nOrder = (n['order_id'] ?? '').toString().trim();
      final nEventGroup =
          _canonicalEventGroup((n['type'] ?? '').toString().trim());
      if (cleanOrderId.isNotEmpty &&
          eventGroup != 'chat_message' &&
          nOrder == cleanOrderId &&
          nEventGroup == eventGroup) {
        return true;
      }
      return (n['title'] ?? '').toString().trim() == title.trim() &&
          (n['body'] ?? '').toString().trim() == body.trim() &&
          nOrder == cleanOrderId;
    });

    if (existingIdx != -1) {
      if (idKey.isNotEmpty) _registerSeenNotificationKey(idKey);
      _registerSeenNotificationKey(dedupeKey);
      return;
    }

    if (idKey.isNotEmpty) _registerSeenNotificationKey(idKey);
    _registerSeenNotificationKey(dedupeKey);

    final entry = <String, dynamic>{
      'id': id,
      'title': title,
      'body': body,
      'type': type,
      if (orderId != null && orderId.isNotEmpty) 'order_id': orderId,
      'is_read': isRead,
      'created_at': createdAt,
    };

    notifications.insert(0, entry);
    if (notifications.length > 100) {
      notifications.removeRange(100, notifications.length);
    }

    unawaited(_persistNotificationsToPrefs());
    _safeNotifyListeners();

    if (showSystemLocal && !isRead) {
      final isOpenChat =
          eventGroup == 'chat_message' && _isChatCurrentlyOpen(cleanOrderId);
      if (!isOpenChat) {
        unawaited(NotificationService.showLocalNotification(
          title,
          body,
          payload: cleanOrderId.isNotEmpty ? cleanOrderId : null,
          dedupeKey: 'feed|$dedupeKey',
        ));
      }
    }
  }

  void addLocalNotification(
    String title,
    String body, {
    String type = 'general',
    String? orderId,
    bool persistToDb = true,
    bool showSystemLocal = true,
  }) {
    final nowIso = DateTime.now().toIso8601String();
    final generatedId = DateTime.now().millisecondsSinceEpoch.toString();

    _addNotificationToFeed(
      id: generatedId,
      title: title,
      body: body,
      type: type,
      orderId: orderId,
      isRead: false,
      createdAt: nowIso,
      showSystemLocal: showSystemLocal,
    );

    // Kept for call-site compatibility. Database notification records are
    // created only by trusted backend services and database triggers.
  }

  bool _doesNotificationRowBelongToCurrentUser(Map<String, dynamic> row) {
    final rowRole =
        (row['recipient_role'] ?? row['recipient_type'] ?? row['role'] ?? '')
            .toString()
            .trim()
            .toLowerCase();
    final rowRecipient =
        (row['recipient_id'] ?? row['user_id'] ?? row['phone'] ?? '')
            .toString()
            .trim();

    if (isAdminLoggedIn && currentCourier == null) {
      return rowRole == 'admin';
    }

    if (currentCourier != null) {
      if (rowRole != 'courier') return false;
      if (rowRecipient.isEmpty) return false;
      final myId = (currentCourier?['id'] ?? '').toString().trim();
      final myName =
          (currentCourier?['name'] ?? '').toString().trim().toLowerCase();
      final canonicalRow =
          _resolveCanonicalCourierId(rowRecipient).toLowerCase();
      return (myId.isNotEmpty &&
              (rowRecipient == myId || canonicalRow == myId.toLowerCase())) ||
          (myName.isNotEmpty && rowRecipient.toLowerCase() == myName);
    }

    if (rowRole != 'customer') return false;
    final myPhone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
    if (myPhone.isEmpty || rowRecipient.isEmpty) return false;
    return _normalizePhone(rowRecipient) == myPhone;
  }

  Future<void> fetchNotificationsFromSupabase() async {
    if (supabase.auth.currentUser == null) return;
    try {
      final role = _currentRecipientRole();
      final recipientId = _currentRecipientId();

      if (role != 'admin' && recipientId.isEmpty) {
        return;
      }

      List<dynamic> response;
      if (role == 'admin') {
        response = await supabase
            .from('notifications')
            .select()
            .eq('recipient_role', 'admin')
            .order('created_at', ascending: false)
            .limit(80)
            .timeout(_fastNetworkTimeout);
      } else if (role == 'courier') {
        final myId = (currentCourier?['id'] ?? '').toString().trim();
        final myName = (currentCourier?['name'] ?? '').toString().trim();
        final filterParts = <String>[
          if (myId.isNotEmpty) 'recipient_id.eq.$myId',
          if (myName.isNotEmpty) 'recipient_id.eq.$myName',
        ];
        if (filterParts.isEmpty) return;

        response = await supabase
            .from('notifications')
            .select()
            .eq('recipient_role', 'courier')
            .or(filterParts.join(','))
            .order('created_at', ascending: false)
            .limit(80)
            .timeout(_fastNetworkTimeout);
      } else {
        final cleanPhone = _normalizePhone(recipientId);
        if (cleanPhone.isEmpty) return;
        response = await supabase
            .from('notifications')
            .select()
            .eq('recipient_role', 'customer')
            .or('recipient_id.eq.$cleanPhone,recipient_id.eq.+967$cleanPhone,recipient_id.eq.0$cleanPhone')
            .order('created_at', ascending: false)
            .limit(80)
            .timeout(_fastNetworkTimeout);
      }

      for (final raw in response.reversed) {
        final row = Map<String, dynamic>.from(raw as Map);
        if (!_doesNotificationRowBelongToCurrentUser(row)) continue;

        final isRead = row['is_read'] == true;
        final createdAtStr =
            row['created_at']?.toString() ?? DateTime.now().toIso8601String();
        final parsedCreated = DateTime.tryParse(createdAtStr)?.toUtc();
        final isFreshUnread = !isRead &&
            parsedCreated != null &&
            DateTime.now().toUtc().difference(parsedCreated).inSeconds <= 90;

        _addNotificationToFeed(
          id: (row['id'] ?? DateTime.now().millisecondsSinceEpoch).toString(),
          title: (row['title'] ?? 'إشعار جديد').toString(),
          body: (row['body'] ?? '').toString(),
          type: (row['event_type'] ?? row['type'] ?? 'general').toString(),
          orderId: row['order_id']?.toString(),
          isRead: isRead,
          createdAt: createdAtStr,
          showSystemLocal: isFreshUnread,
        );
      }
    } catch (e) {
      debugPrint('خطأ في جلب الإشعارات: $e');
    }
  }

  void listenToNotificationsRealtime() {
    try {
      if (_notificationsChannel != null) {
        unawaited(supabase.removeChannel(_notificationsChannel!));
        _notificationsChannel = null;
      }

      if (supabase.auth.currentUser == null) return;

      final role = _currentRecipientRole();
      final recipientId = _currentRecipientId();
      if (role != 'admin' && recipientId.isEmpty) {
        return;
      }

      final channelName =
          'public_notifications_${role}_${recipientId.isEmpty ? 'all' : recipientId}';

      _notificationsChannel = supabase
          .channel(channelName)
          .onPostgresChanges(
            event: PostgresChangeEvent.insert,
            schema: 'public',
            table: 'notifications',
            callback: (payload) {
              if (_isDisposed) return;
              final row = Map<String, dynamic>.from(payload.newRecord);
              if (!_doesNotificationRowBelongToCurrentUser(row)) {
                return;
              }

              _addNotificationToFeed(
                id: (row['id'] ?? DateTime.now().millisecondsSinceEpoch)
                    .toString(),
                title: (row['title'] ?? 'إشعار جديد').toString(),
                body: (row['body'] ?? '').toString(),
                type: (row['event_type'] ?? row['type'] ?? 'general').toString(),
                orderId: row['order_id']?.toString(),
                isRead: row['is_read'] == true,
                createdAt: row['created_at']?.toString() ??
                    DateTime.now().toIso8601String(),
                showSystemLocal: true,
              );
            },
          )
          .subscribe();
    } catch (e) {
      debugPrint('خطأ في Realtime الإشعارات: $e');
    }
  }

  Future<void> markNotificationAsRead(String notificationId) async {
    final idx =
        notifications.indexWhere((n) => n['id'].toString() == notificationId);
    if (idx != -1) {
      notifications[idx]['is_read'] = true;
      unawaited(_persistNotificationsToPrefs());
      _safeNotifyListeners();
    }

    if (supabase.auth.currentUser == null) return;
    try {
      final intId = int.tryParse(notificationId);
      if (intId != null) {
        await supabase
            .from('notifications')
            .update({'is_read': true})
            .eq('id', intId)
            .timeout(_fastNetworkTimeout);
      } else {
        await supabase
            .from('notifications')
            .update({'is_read': true})
            .eq('id', notificationId)
            .timeout(_fastNetworkTimeout);
      }
    } catch (_) {}
  }

  Future<void> markAllNotificationsAsRead() async {
    for (final n in notifications) {
      n['is_read'] = true;
    }
    unawaited(_persistNotificationsToPrefs());
    _safeNotifyListeners();

    if (supabase.auth.currentUser == null) return;
    try {
      final role = _currentRecipientRole();
      final recipientId = _currentRecipientId();
      if (role == 'admin') {
        await supabase
            .from('notifications')
            .update({'is_read': true})
            .eq('recipient_role', 'admin')
            .eq('is_read', false)
            .timeout(_fastNetworkTimeout);
      } else if (recipientId.isNotEmpty) {
        await supabase
            .from('notifications')
            .update({'is_read': true})
            .eq('recipient_role', role)
            .eq('recipient_id', recipientId)
            .eq('is_read', false)
            .timeout(_fastNetworkTimeout);
      }
    } catch (_) {}
  }

  Future<void> clearAllNotifications() async {
    notifications.clear();
    unawaited(_persistNotificationsToPrefs());
    _safeNotifyListeners();

    if (supabase.auth.currentUser == null) return;
    try {
      final role = _currentRecipientRole();
      final recipientId = _currentRecipientId();
      if (role == 'admin') {
        await supabase
            .from('notifications')
            .delete()
            .eq('recipient_role', 'admin')
            .timeout(_fastNetworkTimeout);
      } else if (recipientId.isNotEmpty) {
        await supabase
            .from('notifications')
            .delete()
            .eq('recipient_role', role)
            .eq('recipient_id', recipientId)
            .timeout(_fastNetworkTimeout);
      }
    } catch (_) {}
  }

  List<Map<String, dynamic>> get adminOrders {
    if (!isAdminLoggedIn) return [];
    final list = List<Map<String, dynamic>>.from(orders);
    list.sort((a, b) {
      final idA = int.tryParse(a['id'].toString()) ?? 0;
      final idB = int.tryParse(b['id'].toString()) ?? 0;
      return idB.compareTo(idA);
    });
    return list;
  }

  List<Map<String, dynamic>> get courierOrders {
    if (currentCourier == null) return [];
    final courierName =
        (currentCourier?['name'] ?? '').toString().trim().toLowerCase();
    final courierId =
        (currentCourier?['id'] ?? '').toString().trim().toLowerCase();

    return orders.where((o) {
      final assignedName = (o['assigned_courier'] ?? o['driver_name'] ?? '')
          .toString()
          .trim()
          .toLowerCase();
      final assignedId =
          (o['courier_id'] ?? '').toString().trim().toLowerCase();
      return (courierName.isNotEmpty && assignedName == courierName) ||
          (courierId.isNotEmpty && assignedId == courierId);
    }).toList();
  }

  List<Map<String, dynamic>> get customerOrders {
    final myPhone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
    if (myPhone.isEmpty) return [];

    return orders.where((o) {
      final orderPhone = _normalizePhone(o['phone']?.toString() ?? '');
      return orderPhone.isNotEmpty && orderPhone == myPhone;
    }).toList();
  }
}

class _UserMock {
  final String name;
  final String phone;
  _UserMock(this.name, this.phone);
}
).hasMatch(trackingCode)) {
        lastOrderTrackingCode = trackingCode;
        await prefs.setString('fast_last_tracking_code', trackingCode);
      } else {
        lastOrderTrackingCode = null;
        await prefs.remove('fast_last_tracking_code');
      }

      _upsertOrderInList(createdOrder);

      if (items == null) {
        clearCart();
      }

      unawaited(fetchPopularStats());
      if (isAdminLoggedIn) {
        unawaited(fetchAdminFinancialReports());
      }
      _safeNotifyListeners();

      final orderPriceLabel = hasCourierPricedItems
          ? 'إجمالي المنتجات ثابتة السعر: ${productsAmount.toStringAsFixed(0)} ر.ي، وتوجد منتجات يحدد المندوب سعرها'
          : (isCourierPricedRequest
              ? 'سيتم تسعير المنتجات من المندوب'
              : 'الإجمالي: ${productsAmount.toStringAsFixed(0)} ر.ي');

      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'admin',
        recipientId: 'all',
        title: 'طلب جديد #$createdOrderId 📦',
        body:
            'العميل: $cleanCustomerName • $orderPriceLabel • العنوان: $cleanAddress.',
        eventType: 'new_order',
        orderId: intOrderId ?? createdOrderId,
      ));

      return createdOrderId;
    } catch (e) {
      debugPrint('خطأ في إنشاء الطلب: $e');
      throw Exception(e.toString().replaceAll('Exception: ', ''));
    } finally {
      _isCreatingOrder = false;
    }
  }

  /// المشرف يحدد رسوم التوصيل (والمندوب إن وُجد).
  Future<void> setOrderDeliveryFee(
    dynamic orderId,
    double deliveryFeeAmount,
    String? assignedCourier,
  ) async {
    final parsedId = int.tryParse(orderId.toString()) ?? orderId;
    final cleanCourier = (assignedCourier ?? '').trim();

    Map<String, dynamic>? existingOrder;
    try {
      final row = await supabase
          .from('orders')
          .select()
          .eq('id', parsedId)
          .maybeSingle()
          .timeout(_fastNetworkTimeout);
      if (row != null) {
        existingOrder = Map<String, dynamic>.from(row);
      }
    } catch (_) {}

    existingOrder ??= orders.firstWhere(
      (o) => o['id'].toString() == orderId.toString(),
      orElse: () => <String, dynamic>{},
    );

    final currentStatus = existingOrder['status']?.toString().trim() ?? '';
    final isCourierPriced = orderHasUnpricedItems(existingOrder);
    final currentProdTotal = getOrderProductsTotal(existingOrder);

    final bool isReassignOnly =
        currentStatus == 'rejectedByCourier' || currentStatus == 'rejected';
    final bool isDirectToCourier = isReassignOnly ||
        currentStatus == 'approvedByCustomer' ||
        currentStatus == 'waitingCourierApproval' ||
        (isCourierPriced && cleanCourier.isNotEmpty);

    final nextStatus = isDirectToCourier
        ? 'approvedByCustomer'
        : 'pricingSentToCustomer';

    final newTotal = currentProdTotal + deliveryFeeAmount;

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/admin/orders/$orderId/pricing',
          {
            'delivery_fee': deliveryFeeAmount,
            'products_total': currentProdTotal,
            'total_price': newTotal,
            'status': nextStatus,
            'assigned_courier': cleanCourier.isNotEmpty ? cleanCourier : null,
          },
          timeout: _fastNetworkTimeout,
        );
      } catch (_) {}
    }

    final resolvedCourierId = cleanCourier.isNotEmpty
        ? await _resolveCanonicalCourierIdAsync(cleanCourier)
        : '';

    final updateMap = <String, dynamic>{
      'delivery_fee': deliveryFeeAmount,
      'products_total': currentProdTotal,
      'total_price': newTotal,
      'total_amount': newTotal,
      'status': nextStatus,
      if (cleanCourier.isNotEmpty) 'assigned_courier': cleanCourier,
      if (resolvedCourierId.isNotEmpty) 'courier_id': resolvedCourierId,
    };

    try {
      await supabase
          .from('orders')
          .update(updateMap)
          .eq('id', parsedId)
          .timeout(_fastNetworkTimeout);
    } catch (_) {
      await supabase
          .from('orders')
          .update({
            'delivery_fee': deliveryFeeAmount,
            'total_price': newTotal,
            'status': nextStatus,
            if (cleanCourier.isNotEmpty) 'assigned_courier': cleanCourier,
          })
          .eq('id', parsedId)
          .timeout(_fastNetworkTimeout);
    }

    final updatedOrder = <String, dynamic>{
      ...existingOrder,
      ...updateMap,
      'id': parsedId,
    };
    _upsertOrderInList(updatedOrder);
    _safeNotifyListeners();

    final custPhone = _normalizePhone(updatedOrder['phone']?.toString() ?? '');
    if (custPhone.isNotEmpty && !isCourierPriced) {
      final bodyText = isReassignOnly
          ? 'تم تعيين مندوب جديد ($cleanCourier) لتوصيل طلبك #$orderId.'
          : 'تم تحديد رسوم التوصيل (${deliveryFeeAmount.toStringAsFixed(0)} ر.ي) • الإجمالي: ${newTotal.toStringAsFixed(0)} ر.ي. يرجى تأكيد الطلب.';

      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'customer',
        recipientId: custPhone,
        title: isReassignOnly
            ? 'تم تعيين مندوب جديد لطلبك #$orderId 🛵'
            : 'تم تسعير توصيل طلبك #$orderId 💰',
        body: bodyText,
        eventType: isReassignOnly ? 'courier_reassigned' : 'pricing_sent',
        orderId: parsedId,
      ));
    }

    if (cleanCourier.isNotEmpty && nextStatus == 'approvedByCustomer') {
      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'courier',
        recipientId:
            resolvedCourierId.isNotEmpty ? resolvedCourierId : cleanCourier,
        title: isCourierPriced
            ? 'طلب جديد للتسعير والتوصيل #$orderId 🛵'
            : 'طلب جديد مُسند إليك #$orderId 🛵',
        body: isCourierPriced
            ? 'يرجى تحديد سعر المنتجات وإرساله للعميل • رسوم التوصيل: ${deliveryFeeAmount.toStringAsFixed(0)} ر.ي.'
            : 'العنوان: ${updatedOrder['address'] ?? 'غير محدد'} • رسوم التوصيل: ${deliveryFeeAmount.toStringAsFixed(0)} ر.ي.',
        eventType: 'courier_assigned',
        orderId: parsedId,
      ));
    }
  }

  /// إسناد الطلب مباشرة لمندوب مع الإبقاء على رسوم التوصيل الحالية
  Future<void> assignOrderToCourier(
    dynamic orderId,
    String courierName, {
    double? deliveryFeeAmount,
  }) async {
    final idx = orders.indexWhere((o) => o['id'].toString() == orderId.toString());
    final existingFee = deliveryFeeAmount ??
        (idx >= 0 ? getOrderDeliveryFee(orders[idx]) : 0.0);
    await setOrderDeliveryFee(orderId, existingFee, courierName);
  }

  /// المندوب يحدد سعر غير المسعّر ويُجمع (المسعّر + غير المسعّر + التوصيل) مرة واحدة للإجمالي
  Future<void> setFinalOrderPricingByCourier(
    dynamic orderId,
    double productsPrice,
    double deliveryFeeAmount, {
    double? variableItemsPrice,
  }) async {
    final parsedId = int.tryParse(orderId.toString()) ?? orderId;
    final idx = orders.indexWhere((o) => o['id'].toString() == orderId.toString());
    Map<String, dynamic> targetOrder = idx >= 0
        ? Map<String, dynamic>.from(orders[idx])
        : <String, dynamic>{'id': parsedId};

    if (idx < 0) {
      try {
        final row = await supabase
            .from('orders')
            .select()
            .eq('id', parsedId)
            .maybeSingle()
            .timeout(_fastNetworkTimeout);
        if (row != null) {
          targetOrder = Map<String, dynamic>.from(row);
        }
      } catch (_) {}
    }

    final existingPricedProducts = getOrderProductsTotal(targetOrder);
    final combinedProductsTotal =
        (existingPricedProducts > 0 && productsPrice < existingPricedProducts)
            ? (existingPricedProducts + productsPrice)
            : productsPrice;
    final resolvedDeliveryFee =
        deliveryFeeAmount > 0 ? deliveryFeeAmount : getOrderDeliveryFee(targetOrder);
    final total = combinedProductsTotal + resolvedDeliveryFee;

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/courier/orders/$orderId/final-pricing',
          {
            'products_price': combinedProductsTotal,
            'products_total': combinedProductsTotal,
            'delivery_fee': resolvedDeliveryFee,
            'total_price': total,
            'status': 'finalPricingSentToCustomer',
          },
          timeout: _fastNetworkTimeout,
        );
      } catch (_) {}
    }

    // ملاحظة: عمود items_price غير موجود في جدول orders، وإرساله كان يفشل
    // التحديث بالكامل ويسقط على تحديث احتياطي لا يحفظ products_total،
    // فتبقى أسعار المنتجات القديمة ظاهرة في شاشات العميل والمشرف.
    final payload = <String, dynamic>{
      'products_total': combinedProductsTotal,
      'delivery_fee': resolvedDeliveryFee,
      'total_price': total,
      'total_amount': total,
      'status': 'finalPricingSentToCustomer',
    };
    final extendedPayload = <String, dynamic>{
      ...payload,
      if (variableItemsPrice != null) 'variable_items_price': variableItemsPrice,
      'courier_priced_at': DateTime.now().toUtc().toIso8601String(),
    };

    try {
      await supabase
          .from('orders')
          .update(extendedPayload)
          .eq('id', parsedId)
          .timeout(_fastNetworkTimeout);
    } catch (_) {
      // احتياطي: نفس الحقول الأساسية بدون الأعمدة الإضافية، مع حفظ products_total.
      await supabase
          .from('orders')
          .update(payload)
          .eq('id', parsedId)
          .timeout(_fastNetworkTimeout);
    }

    targetOrder = _normalizeOrderFinancials({
      ...targetOrder,
      ...extendedPayload,
      'id': parsedId,
    });
    _upsertOrderInList(targetOrder);
    _safeNotifyListeners();

    final custPhone = _normalizePhone(targetOrder['phone']?.toString() ?? '');
    if (custPhone.isNotEmpty) {
      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'customer',
        recipientId: custPhone,
        title: 'تم تحديد السعر النهائي لطلبك #$orderId 🧾',
        body:
            'المنتجات: ${combinedProductsTotal.toStringAsFixed(0)} ر.ي • رسوم التوصيل: ${resolvedDeliveryFee.toStringAsFixed(0)} ر.ي • الإجمالي: ${total.toStringAsFixed(0)} ر.ي. يرجى الموافقة على الطلب.',
        eventType: 'final_pricing_sent',
        orderId: parsedId,
      ));
    }
  }

  Future<void> courierSubmitProductsPrice(
    dynamic positionalOrderId,
    double? positionalProductsPrice, {
    dynamic orderId,
    double? productsPrice,
    double? fixedProductsPrice,
    double? deliveryFeeAmount,
  }) async {
    final resolvedOrderId = orderId ?? positionalOrderId;
    final unpricedInput = productsPrice ?? positionalProductsPrice ?? 0.0;
    if (resolvedOrderId == null) {
      throw Exception('رقم الطلب غير محدد.');
    }
    final idx = orders
        .indexWhere((o) => o['id'].toString() == resolvedOrderId.toString());
    final existing = idx >= 0 ? orders[idx] : <String, dynamic>{};
    final existingFixed = fixedProductsPrice ?? getOrderProductsTotal(existing);
    final combinedProductsPrice =
        (fixedProductsPrice != null)
            ? (existingFixed + unpricedInput)
            : (existingFixed > 0 && unpricedInput != existingFixed
                ? (existingFixed + unpricedInput)
                : unpricedInput);
    final fee = deliveryFeeAmount ?? getOrderDeliveryFee(existing);
    await setFinalOrderPricingByCourier(
      resolvedOrderId,
      combinedProductsPrice,
      fee,
      variableItemsPrice: unpricedInput,
    );
  }

  Future<void> approveOrderPricingByCustomer(dynamic orderId) async {
    final parsedId = int.tryParse(orderId.toString()) ?? orderId;
    final idx = orders.indexWhere((o) => o['id'].toString() == orderId.toString());
    final existing = idx >= 0 ? orders[idx] : <String, dynamic>{};
    final currentStatus = (existing['status'] ?? '').toString().trim();
    final assignedCourier =
        (existing['assigned_courier'] ?? existing['driver_name'] ?? '')
            .toString()
            .trim();

    final bool isFinalPricingApproval =
        currentStatus == 'finalPricingSentToCustomer' ||
            currentStatus == 'final_pricing_sent_to_customer';

    final String nextStatus = isFinalPricingApproval
        ? 'finalPricingApproved'
        : 'approvedByCustomer';

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/customer/orders/$orderId/approve',
          {
            'status': nextStatus,
          },
          timeout: _fastNetworkTimeout,
        );
      } catch (_) {}
    }

    await supabase
        .from('orders')
        .update({'status': nextStatus})
        .eq('id', parsedId)
        .timeout(_fastNetworkTimeout);

    if (idx >= 0) {
      orders[idx] = _normalizeOrderFinancials({
        ...orders[idx],
        'status': nextStatus,
      });
    }
    _safeNotifyListeners();

    unawaited(_dispatchUnifiedPushEvent(
      recipientType: 'admin',
      recipientId: 'all',
      title: isFinalPricingApproval
          ? 'وافق العميل على السعر النهائي للطلب #$orderId ✅'
          : 'وافق العميل على تسعير الطلب #$orderId ✅',
      body: assignedCourier.isNotEmpty
          ? 'المندوب المعين: $assignedCourier.'
          : 'بانتظار إسناد الطلب للمندوب.',
      eventType: 'approved_by_customer',
      orderId: parsedId,
    ));

    if (assignedCourier.isNotEmpty) {
      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'courier',
        recipientId: assignedCourier,
        title: isFinalPricingApproval
            ? 'وافق العميل على السعر النهائي #$orderId ✅'
            : 'طلب جاهز للتوصيل #$orderId 🛵',
        body: isFinalPricingApproval
            ? 'ابدأ الآن بتوصيل الطلب إلى العميل • العنوان: ${existing['address'] ?? 'غير محدد'}.'
            : 'وافق العميل على التسعير • العنوان: ${existing['address'] ?? 'غير محدد'}.',
        eventType: isFinalPricingApproval
            ? 'approved_by_customer'
            : 'courier_assigned',
        orderId: parsedId,
      ));
    }
  }

  Future<void> customerApprovePricing(dynamic orderId) =>
      approveOrderPricingByCustomer(orderId);

  Future<void> customerConfirmOrder(dynamic orderId) =>
      approveOrderPricingByCustomer(orderId);

  Future<void> rejectOrderPricingByCustomer(dynamic orderId) async {
    final parsedId = int.tryParse(orderId.toString()) ?? orderId;
    final idx = orders.indexWhere((o) => o['id'].toString() == orderId.toString());
    final existing = idx >= 0 ? orders[idx] : <String, dynamic>{};
    final assignedCourier =
        (existing['assigned_courier'] ?? existing['driver_name'] ?? '')
            .toString()
            .trim();

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/customer/orders/$orderId/cancel',
          {
            'status': 'cancelled',
          },
          timeout: _fastNetworkTimeout,
        );
      } catch (_) {}
    }

    await supabase
        .from('orders')
        .update({'status': 'cancelled'})
        .eq('id', parsedId)
        .timeout(_fastNetworkTimeout);

    if (idx >= 0) {
      orders[idx] = _normalizeOrderFinancials({
        ...orders[idx],
        'status': 'cancelled',
      });
    }
    _safeNotifyListeners();

    unawaited(_dispatchUnifiedPushEvent(
      recipientType: 'admin',
      recipientId: 'all',
      title: 'رفض/ألغى العميل الطلب #$orderId 🚫',
      body: 'تم إلغاء الطلب من قِبل العميل.',
      eventType: 'order_cancelled',
      orderId: parsedId,
    ));

    if (assignedCourier.isNotEmpty) {
      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'courier',
        recipientId: assignedCourier,
        title: 'تم إلغاء الطلب #$orderId 🚫',
        body: 'قام العميل بإلغاء الطلب.',
        eventType: 'order_cancelled',
        orderId: parsedId,
      ));
    }
  }

  Future<void> customerCancelOrder(dynamic orderId) =>
      rejectOrderPricingByCustomer(orderId);

  Future<void> acceptOrderByCourier(dynamic orderId, String courierName) async {
    final parsedId = int.tryParse(orderId.toString()) ?? orderId;
    final cleanCourier = courierName.trim();
    final idx = orders.indexWhere((o) => o['id'].toString() == orderId.toString());
    final existing = idx >= 0 ? orders[idx] : <String, dynamic>{};

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/courier/orders/$orderId/accept',
          {
            'courier_name': cleanCourier,
            'status': 'acceptedByCourier',
          },
          timeout: _fastNetworkTimeout,
        );
      } catch (_) {}
    }

    final courierId = (currentCourier?['id'] ?? '').toString().trim();
    final payload = <String, dynamic>{
      'status': 'acceptedByCourier',
      'assigned_courier': cleanCourier,
      'driver_name': cleanCourier,
      if (courierId.isNotEmpty) 'courier_id': courierId,
    };

    try {
      await supabase
          .from('orders')
          .update(payload)
          .eq('id', parsedId)
          .timeout(_fastNetworkTimeout);
    } catch (_) {
      await supabase
          .from('orders')
          .update({
            'status': 'acceptedByCourier',
            'assigned_courier': cleanCourier,
          })
          .eq('id', parsedId)
          .timeout(_fastNetworkTimeout);
    }

    if (idx >= 0) {
      orders[idx] = _normalizeOrderFinancials({
        ...orders[idx],
        ...payload,
      });
    }
    _safeNotifyListeners();

    final custPhone = _normalizePhone(existing['phone']?.toString() ?? '');
    if (custPhone.isNotEmpty) {
      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'customer',
        recipientId: custPhone,
        title: 'قبل المندوب طلبك #$orderId 🛵',
        body: 'المندوب $cleanCourier في طريقه لتجهيز وتوصيل طلبك.',
        eventType: 'courier_assigned',
        orderId: parsedId,
      ));
    }

    unawaited(_dispatchUnifiedPushEvent(
      recipientType: 'admin',
      recipientId: 'all',
      title: 'قبل المندوب $cleanCourier الطلب #$orderId ✅',
      body: 'بدأ المندوب العمل على الطلب.',
      eventType: 'courier_accepted',
      orderId: parsedId,
    ));
  }

  Future<void> rejectOrderByCourier(dynamic orderId, String courierName) async {
    final parsedId = int.tryParse(orderId.toString()) ?? orderId;
    final cleanCourier = courierName.trim();

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/courier/orders/$orderId/reject',
          {
            'courier_name': cleanCourier,
            'status': 'rejectedByCourier',
          },
          timeout: _fastNetworkTimeout,
        );
      } catch (_) {}
    }

    await supabase
        .from('orders')
        .update({
          'status': 'rejectedByCourier',
          'assigned_courier': null,
          'courier_id': null,
        })
        .eq('id', parsedId)
        .timeout(_fastNetworkTimeout);

    final idx = orders.indexWhere((o) => o['id'].toString() == orderId.toString());
    if (idx >= 0) {
      orders[idx] = _normalizeOrderFinancials({
        ...orders[idx],
        'status': 'rejectedByCourier',
        'assigned_courier': null,
        'courier_id': null,
      });
    }
    _safeNotifyListeners();

    unawaited(_dispatchUnifiedPushEvent(
      recipientType: 'admin',
      recipientId: 'all',
      title: 'رفض المندوب $cleanCourier الطلب #$orderId ⚠️',
      body: 'يرجى إعادة إسناد الطلب لمندوب آخر.',
      eventType: 'courier_rejected',
      orderId: parsedId,
    ));
  }

  /// استجابة المندوب للطلب (قبول أو رفض) مع توافق التسميات
  Future<void> courierRespondToOrder(
    dynamic orderId,
    bool accepted, [
    String? courierName,
  ]) async {
    final resolvedCourier = (courierName != null && courierName.trim().isNotEmpty)
        ? courierName.trim()
        : (currentCourier?['name'] ?? '').toString().trim();
    if (accepted) {
      await acceptOrderByCourier(orderId, resolvedCourier);
    } else {
      await rejectOrderByCourier(orderId, resolvedCourier);
    }
  }

  /// تحديث وصول المندوب إلى موقع العميل
  Future<void> courierUpdateArrival(dynamic orderId) async {
    await updateOrderStatus(orderId, 'arrivedToCustomer');
  }

  /// تأكيد تسليم الطلب بنجاح
  Future<void> markOrderDelivered(dynamic orderId) async {
    await updateOrderStatus(orderId, 'delivered');
  }

  Future<void> updateOrderStatus(dynamic orderId, String newStatus) async {
    final parsedId = int.tryParse(orderId.toString()) ?? orderId;
    final cleanStatus = newStatus.trim();
    final idx = orders.indexWhere((o) => o['id'].toString() == orderId.toString());
    final existing = idx >= 0 ? orders[idx] : <String, dynamic>{};

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/orders/$orderId/status',
          {
            'status': cleanStatus,
          },
          timeout: _fastNetworkTimeout,
        );
      } catch (_) {}
    }

    await supabase
        .from('orders')
        .update({'status': cleanStatus})
        .eq('id', parsedId)
        .timeout(_fastNetworkTimeout);

    if (idx >= 0) {
      orders[idx] = _normalizeOrderFinancials({
        ...orders[idx],
        'status': cleanStatus,
      });
    }
    if (isAdminLoggedIn) {
      unawaited(fetchAdminFinancialReports());
    }
    _safeNotifyListeners();

    final custPhone = _normalizePhone(existing['phone']?.toString() ?? '');
    if (custPhone.isNotEmpty) {
      String? title;
      String? body;
      String eventType = cleanStatus;

      if (cleanStatus == 'onTheWay' || cleanStatus == 'on_the_way') {
        title = 'المندوب في الطريق إليك #$orderId 🚀';
        body = 'طلبك الآن في طريقه إلى موقعك.';
        eventType = 'on_the_way';
      } else if (cleanStatus == 'arrivedToCustomer' ||
          cleanStatus == 'arrived') {
        title = 'وصل المندوب إلى موقعك #$orderId 📍';
        body = 'المندوب بانتظارك لاستلام الطلب.';
        eventType = 'arrived';
      } else if (cleanStatus == 'delivered') {
        title = 'تم تسليم طلبك #$orderId بنجاح ✅';
        body = 'نتمنى لك تجربة موفقة، يسعدنا تقييمك للمندوب والمطعم ⭐.';
        eventType = 'delivered';
      } else if (cleanStatus == 'cancelled' ||
          cleanStatus == 'cancelledByCustomer') {
        title = 'تم إلغاء الطلب #$orderId 🚫';
        body = 'تم إلغاء الطلب.';
        eventType = 'cancelled';
      }

      if (title != null && body != null) {
        unawaited(_dispatchUnifiedPushEvent(
          recipientType: 'customer',
          recipientId: custPhone,
          title: title,
          body: body,
          eventType: eventType,
          orderId: parsedId,
        ));
      }
    }

    if (cleanStatus == 'delivered') {
      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'admin',
        recipientId: 'all',
        title: 'تم تسليم الطلب #$orderId بنجاح 🎉',
        body: 'تم إكمال توصيل الطلب.',
        eventType: 'order_delivered',
        orderId: parsedId,
      ));
    }
  }

  List<ProductModel> _products = [];
  List<ProductModel> get products => List.unmodifiable(_products);

  Future<void> fetchProductsFromSupabase() async {
    try {
      final response = await supabase
          .from('products')
          .select()
          .timeout(_fastNetworkTimeout);
      final listData = List<dynamic>.from(response);

      unawaited(_localStorage.cacheProducts(listData));

      _products = listData.map((p) {
        final pMap = Map<String, dynamic>.from(p);
        final rawCat =
            (pMap['category'] ?? pMap['section'] ?? 'المطاعم').toString().trim();
        final normalizedCat =
            (rawCat == 'المشاريع المنزلية' || rawCat == 'home_projects')
                ? 'مشاريع منزلية'
                : rawCat;
        final rawStore = (pMap['restaurant_name'] ??
                pMap['restaurantName'] ??
                pMap['store_name'] ??
                pMap['project_name'] ??
                '')
            .toString()
            .trim();
        final resolvedStore = rawStore.isNotEmpty ? rawStore : 'متجر عام';
        final rawSubCat = (pMap['sub_category'] ??
                pMap['subCategory'] ??
                pMap['section_name'] ??
                pMap['food_type'] ??
                '')
            .toString()
            .trim();
        final rawImg = _extractLogoUrl(pMap).isNotEmpty
            ? _extractLogoUrl(pMap)
            : _resolveFallbackLogoForName(resolvedStore);

        final isVarPrice =
            parseBoolValue(pMap['is_variable_price'], fallback: false) ||
                parseBoolValue(pMap['isVariablePrice'], fallback: false);

        return ProductModel(
          id: pMap['id'].toString(),
          name: (pMap['name'] ?? '').toString().trim(),
          description: (pMap['description'] ?? '').toString().trim(),
          restaurantName: resolvedStore,
          price: double.tryParse(pMap['price']?.toString() ?? '') ?? 0.0,
          category: normalizedCat,
          subCategory: rawSubCat,
          available: parseBoolValue(pMap['available'], fallback: true),
          imageUrl: rawImg,
          unit: (pMap['unit'] ?? 'حبة').toString().trim(),
          isVariablePrice: isVarPrice,
        );
      }).toList();

      _products.sort(
          (a, b) => getProductOrderScore(b).compareTo(getProductOrderScore(a)));
      _invalidateCatalogCaches();

      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في جلب المنتجات من السحابة، جاري جلب المحلي: $e');
      final cached = await _localStorage.getCachedProducts();
      if (cached.isNotEmpty) {
        _products = cached;
        _products.sort((a, b) =>
            getProductOrderScore(b).compareTo(getProductOrderScore(a)));
        _invalidateCatalogCaches();
        _safeNotifyListeners();
      }
    }
  }

  /// إضافة منتج جديد (تستدعي addProductToSupabase مباشرة)
  Future<void> addProduct(ProductModel product) =>
      addProductToSupabase(product);

  Future<void> addProductToSupabase(ProductModel product) async {
    final cleanCat = (product.category == 'المشاريع المنزلية')
        ? 'مشاريع منزلية'
        : product.category;
    final cleanSubCat = product.subCategory.trim();

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/admin/products',
          {
            'name': product.name.trim(),
            'description': product.description.trim(),
            'restaurant_name': product.restaurantName.trim(),
            'price': product.isVariablePrice ? 0.0 : product.price,
            'category': cleanCat.trim(),
            'sub_category': cleanSubCat,
            'available': product.available,
            'image_url': product.imageUrl.trim(),
            'unit': product.unit.trim().isNotEmpty ? product.unit.trim() : 'حبة',
            'is_variable_price': product.isVariablePrice,
          },
          timeout: _fastNetworkTimeout,
        );
        await fetchProductsFromSupabase();
        return;
      } catch (_) {}
    }

    final basePayload = <String, dynamic>{
      'name': product.name.trim(),
      'description': product.description.trim(),
      'restaurant_name': product.restaurantName.trim(),
      'price': product.isVariablePrice ? 0.0 : product.price,
      'category': cleanCat.trim(),
      'sub_category': cleanSubCat,
      'available': product.available,
      'image_url': product.imageUrl.trim(),
      'unit': product.unit.trim().isNotEmpty ? product.unit.trim() : 'حبة',
      'is_variable_price': product.isVariablePrice,
    };

    try {
      await supabase
          .from('products')
          .insert(basePayload)
          .timeout(_fastNetworkTimeout);
    } catch (_) {
      final fallbackPayload = Map<String, dynamic>.from(basePayload)
        ..remove('unit')
        ..remove('is_variable_price');
      try {
        await supabase
            .from('products')
            .insert(fallbackPayload)
            .timeout(_fastNetworkTimeout);
      } catch (__) {
        fallbackPayload.remove('sub_category');
        await supabase
            .from('products')
            .insert(fallbackPayload)
            .timeout(_fastNetworkTimeout);
      }
    }
    await fetchProductsFromSupabase();
  }

  /// تحديث منتج حالي (تستدعي updateProductInSupabase مباشرة)
  Future<void> updateProduct(ProductModel product) =>
      updateProductInSupabase(product);

  Future<void> updateProductInSupabase(ProductModel product) async {
    final intId = int.tryParse(product.id);
    final cleanCat = (product.category == 'المشاريع المنزلية')
        ? 'مشاريع منزلية'
        : product.category;
    final cleanSubCat = product.subCategory.trim();

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/admin/products/${Uri.encodeComponent(product.id)}/update',
          {
            'name': product.name.trim(),
            'description': product.description.trim(),
            'restaurant_name': product.restaurantName.trim(),
            'price': product.isVariablePrice ? 0.0 : product.price,
            'category': cleanCat.trim(),
            'sub_category': cleanSubCat,
            'available': product.available,
            'image_url': product.imageUrl.trim(),
            'unit': product.unit.trim().isNotEmpty ? product.unit.trim() : 'حبة',
            'is_variable_price': product.isVariablePrice,
          },
          timeout: _fastNetworkTimeout,
        );
        await fetchProductsFromSupabase();
        return;
      } catch (_) {}
    }

    final payload = <String, dynamic>{
      'name': product.name.trim(),
      'description': product.description.trim(),
      'restaurant_name': product.restaurantName.trim(),
      'price': product.isVariablePrice ? 0.0 : product.price,
      'category': cleanCat.trim(),
      'sub_category': cleanSubCat,
      'available': product.available,
      'image_url': product.imageUrl.trim(),
      'unit': product.unit.trim().isNotEmpty ? product.unit.trim() : 'حبة',
      'is_variable_price': product.isVariablePrice,
    };

    try {
      if (intId != null) {
        await supabase
            .from('products')
            .update(payload)
            .eq('id', intId)
            .timeout(_fastNetworkTimeout);
      } else {
        await supabase
            .from('products')
            .update(payload)
            .eq('id', product.id)
            .timeout(_fastNetworkTimeout);
      }
    } catch (_) {
      final fallbackPayload = Map<String, dynamic>.from(payload)
        ..remove('unit')
        ..remove('is_variable_price');
      try {
        if (intId != null) {
          await supabase
              .from('products')
              .update(fallbackPayload)
              .eq('id', intId)
              .timeout(_fastNetworkTimeout);
        } else {
          await supabase
              .from('products')
              .update(fallbackPayload)
              .eq('id', product.id)
              .timeout(_fastNetworkTimeout);
        }
      } catch (__) {
        fallbackPayload.remove('sub_category');
        if (intId != null) {
          await supabase
              .from('products')
              .update(fallbackPayload)
              .eq('id', intId)
              .timeout(_fastNetworkTimeout);
        } else {
          await supabase
              .from('products')
              .update(fallbackPayload)
              .eq('id', product.id)
              .timeout(_fastNetworkTimeout);
        }
      }
    }
    await fetchProductsFromSupabase();
  }

  Future<void> deleteProductFromSupabase(String id) async {
    final intId = int.tryParse(id);

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/admin/products/${Uri.encodeComponent(id)}/delete',
          {},
          timeout: _fastNetworkTimeout,
        );
        await fetchProductsFromSupabase();
        return;
      } catch (_) {}
    }

    if (intId != null) {
      await supabase
          .from('products')
          .delete()
          .eq('id', intId)
          .timeout(_fastNetworkTimeout);
    } else {
      await supabase
          .from('products')
          .delete()
          .eq('id', id)
          .timeout(_fastNetworkTimeout);
    }
    await fetchProductsFromSupabase();
  }

  /// إضافة أو تحديث منتج حسب وجوده مسبقاً في قاعدة البيانات أو القائمة المحلية
  Future<void> upsertProduct(ProductModel product) async {
    final cleanId = product.id.trim();
    final intId = int.tryParse(cleanId);

    bool existsInDb = false;
    if (cleanId.isNotEmpty) {
      try {
        final existing = await supabase
            .from('products')
            .select('id')
            .eq('id', intId ?? cleanId)
            .maybeSingle()
            .timeout(_fastNetworkTimeout);
        existsInDb = existing != null;
      } catch (_) {
        existsInDb = _products.any((p) => p.id.trim() == cleanId);
      }
    }

    if (existsInDb) {
      await updateProductInSupabase(product);
    } else {
      await addProductToSupabase(product);
    }
  }

  /// حذف منتج من قاعدة البيانات وتحديث الحالة
  Future<void> removeProduct(String productId) async {
    await deleteProductFromSupabase(productId);
  }

  // =========================================================================
  // نظام الإشعارات الموحد والمنع التام للتكرار والفصل بين الأدوار
  // =========================================================================

  List<Map<String, dynamic>> notifications = [];

  int get unreadNotificationsCount =>
      notifications.where((n) => n['is_read'] != true).length;

  void _registerSeenNotificationKey(String key) {
    if (_seenNotificationKeys.contains(key)) return;
    _seenNotificationKeys.add(key);
    _seenNotificationOrder.add(key);
    while (_seenNotificationOrder.length > 400) {
      final oldest = _seenNotificationOrder.removeAt(0);
      _seenNotificationKeys.remove(oldest);
    }
  }

  String _currentRecipientRole() {
    if (isAdminLoggedIn && currentCourier == null) return 'admin';
    if (currentCourier != null) return 'courier';
    return 'customer';
  }

  String _currentRecipientId() {
    if (isAdminLoggedIn && currentCourier == null) {
      final adminId = _activeAdminRowId?.toString().trim() ?? '';
      return adminId.isNotEmpty ? adminId : 'all';
    }
    if (currentCourier != null) {
      final id = currentCourier?['id']?.toString().trim() ?? '';
      if (id.isNotEmpty) return id;
      return currentCourier?['name']?.toString().trim() ?? '';
    }
    return _normalizePhone(userProfile?['phone']?.toString() ?? '');
  }

  String _notificationsPrefsKeyForCurrentRole() {
    final role = _currentRecipientRole();
    final recipientId = _currentRecipientId().trim();
    if (recipientId.isEmpty) {
      return 'fast_notifications_${role}_guest';
    }
    return 'fast_notifications_${role}_$recipientId';
  }

  Future<void> _persistNotificationsToPrefs() async {
    try {
      final prefs = await _getPrefs();
      final key = _notificationsPrefsKeyForCurrentRole();
      final trimmed = notifications.take(80).toList();
      await prefs.setString(key, jsonEncode(trimmed));
    } catch (e) {
      debugPrint('تعذر حفظ الإشعارات محلياً: $e');
    }
  }

  Future<void> _loadSavedNotificationsForCurrentRole() async {
    try {
      final prefs = await _getPrefs();
      final key = _notificationsPrefsKeyForCurrentRole();
      final raw = prefs.getString(key);
      if (raw == null || raw.isEmpty) {
        notifications = [];
        _safeNotifyListeners();
        return;
      }
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        final loaded = <Map<String, dynamic>>[];
        for (final item in decoded) {
          if (item is Map) {
            final mapItem = Map<String, dynamic>.from(item);
            loaded.add(mapItem);
            final idStr = mapItem['id']?.toString() ?? '';
            if (idStr.isNotEmpty) {
              _registerSeenNotificationKey('notif_id_$idStr');
            }
          }
        }
        notifications = loaded;
        _safeNotifyListeners();
      }
    } catch (e) {
      debugPrint('تعذر تحميل الإشعارات المحفوظة: $e');
    }
  }

  String _buildNotificationDedupeKey({
    String? id,
    required String title,
    required String body,
    required String type,
    String? orderId,
    String? createdAt,
  }) {
    final cleanOrderId = (orderId ?? '').trim();
    final eventGroup = _canonicalEventGroup(type);
    if (cleanOrderId.isNotEmpty && eventGroup != 'chat_message') {
      return 'order_event|$cleanOrderId|$eventGroup';
    }
    final cleanId = (id ?? '').trim();
    if (cleanId.isNotEmpty && !cleanId.startsWith('17')) {
      return 'id|$cleanId';
    }
    final timeBucket =
        (createdAt != null && createdAt.length >= 16) ? createdAt.substring(0, 16) : '';
    return 'msg|$cleanOrderId|$type|${title.trim()}|${body.trim()}|$timeBucket';
  }

  void _addNotificationToFeed({
    required String id,
    required String title,
    required String body,
    required String type,
    String? orderId,
    required bool isRead,
    required String createdAt,
    bool showSystemLocal = false,
  }) {
    final eventGroup = _canonicalEventGroup(type);
    final cleanOrderId = (orderId ?? '').trim();
    final idKey = id.trim().isNotEmpty ? 'notif_id_${id.trim()}' : '';
    final dedupeKey = _buildNotificationDedupeKey(
      id: id,
      title: title,
      body: body,
      type: type,
      orderId: orderId,
      createdAt: createdAt,
    );

    if ((idKey.isNotEmpty && _seenNotificationKeys.contains(idKey)) ||
        _seenNotificationKeys.contains(dedupeKey)) {
      return;
    }

    final existingIdx = notifications.indexWhere((n) {
      if (id.trim().isNotEmpty && n['id']?.toString().trim() == id.trim()) {
        return true;
      }
      final nOrder = (n['order_id'] ?? '').toString().trim();
      final nEventGroup =
          _canonicalEventGroup((n['type'] ?? '').toString().trim());
      if (cleanOrderId.isNotEmpty &&
          eventGroup != 'chat_message' &&
          nOrder == cleanOrderId &&
          nEventGroup == eventGroup) {
        return true;
      }
      return (n['title'] ?? '').toString().trim() == title.trim() &&
          (n['body'] ?? '').toString().trim() == body.trim() &&
          nOrder == cleanOrderId;
    });

    if (existingIdx != -1) {
      if (idKey.isNotEmpty) _registerSeenNotificationKey(idKey);
      _registerSeenNotificationKey(dedupeKey);
      return;
    }

    if (idKey.isNotEmpty) _registerSeenNotificationKey(idKey);
    _registerSeenNotificationKey(dedupeKey);

    final entry = <String, dynamic>{
      'id': id,
      'title': title,
      'body': body,
      'type': type,
      if (orderId != null && orderId.isNotEmpty) 'order_id': orderId,
      'is_read': isRead,
      'created_at': createdAt,
    };

    notifications.insert(0, entry);
    if (notifications.length > 100) {
      notifications.removeRange(100, notifications.length);
    }

    unawaited(_persistNotificationsToPrefs());
    _safeNotifyListeners();

    if (showSystemLocal && !isRead) {
      final isOpenChat =
          eventGroup == 'chat_message' && _isChatCurrentlyOpen(cleanOrderId);
      if (!isOpenChat) {
        unawaited(NotificationService.showLocalNotification(
          title,
          body,
          payload: cleanOrderId.isNotEmpty ? cleanOrderId : null,
          dedupeKey: 'feed|$dedupeKey',
        ));
      }
    }
  }

  void addLocalNotification(
    String title,
    String body, {
    String type = 'general',
    String? orderId,
    bool persistToDb = true,
    bool showSystemLocal = true,
  }) {
    final nowIso = DateTime.now().toIso8601String();
    final generatedId = DateTime.now().millisecondsSinceEpoch.toString();

    _addNotificationToFeed(
      id: generatedId,
      title: title,
      body: body,
      type: type,
      orderId: orderId,
      isRead: false,
      createdAt: nowIso,
      showSystemLocal: showSystemLocal,
    );

    // Kept for call-site compatibility. Database notification records are
    // created only by trusted backend services and database triggers.
  }

  bool _doesNotificationRowBelongToCurrentUser(Map<String, dynamic> row) {
    final rowRole =
        (row['recipient_role'] ?? row['recipient_type'] ?? row['role'] ?? '')
            .toString()
            .trim()
            .toLowerCase();
    final rowRecipient =
        (row['recipient_id'] ?? row['user_id'] ?? row['phone'] ?? '')
            .toString()
            .trim();

    if (isAdminLoggedIn && currentCourier == null) {
      return rowRole == 'admin';
    }

    if (currentCourier != null) {
      if (rowRole != 'courier') return false;
      if (rowRecipient.isEmpty) return false;
      final myId = (currentCourier?['id'] ?? '').toString().trim();
      final myName =
          (currentCourier?['name'] ?? '').toString().trim().toLowerCase();
      final canonicalRow =
          _resolveCanonicalCourierId(rowRecipient).toLowerCase();
      return (myId.isNotEmpty &&
              (rowRecipient == myId || canonicalRow == myId.toLowerCase())) ||
          (myName.isNotEmpty && rowRecipient.toLowerCase() == myName);
    }

    if (rowRole != 'customer') return false;
    final myPhone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
    if (myPhone.isEmpty || rowRecipient.isEmpty) return false;
    return _normalizePhone(rowRecipient) == myPhone;
  }

  Future<void> fetchNotificationsFromSupabase() async {
    if (supabase.auth.currentUser == null) return;
    try {
      final role = _currentRecipientRole();
      final recipientId = _currentRecipientId();

      if (role != 'admin' && recipientId.isEmpty) {
        return;
      }

      List<dynamic> response;
      if (role == 'admin') {
        response = await supabase
            .from('notifications')
            .select()
            .eq('recipient_role', 'admin')
            .order('created_at', ascending: false)
            .limit(80)
            .timeout(_fastNetworkTimeout);
      } else if (role == 'courier') {
        final myId = (currentCourier?['id'] ?? '').toString().trim();
        final myName = (currentCourier?['name'] ?? '').toString().trim();
        final filterParts = <String>[
          if (myId.isNotEmpty) 'recipient_id.eq.$myId',
          if (myName.isNotEmpty) 'recipient_id.eq.$myName',
        ];
        if (filterParts.isEmpty) return;

        response = await supabase
            .from('notifications')
            .select()
            .eq('recipient_role', 'courier')
            .or(filterParts.join(','))
            .order('created_at', ascending: false)
            .limit(80)
            .timeout(_fastNetworkTimeout);
      } else {
        final cleanPhone = _normalizePhone(recipientId);
        if (cleanPhone.isEmpty) return;
        response = await supabase
            .from('notifications')
            .select()
            .eq('recipient_role', 'customer')
            .or('recipient_id.eq.$cleanPhone,recipient_id.eq.+967$cleanPhone,recipient_id.eq.0$cleanPhone')
            .order('created_at', ascending: false)
            .limit(80)
            .timeout(_fastNetworkTimeout);
      }

      for (final raw in response.reversed) {
        final row = Map<String, dynamic>.from(raw as Map);
        if (!_doesNotificationRowBelongToCurrentUser(row)) continue;

        final isRead = row['is_read'] == true;
        final createdAtStr =
            row['created_at']?.toString() ?? DateTime.now().toIso8601String();
        final parsedCreated = DateTime.tryParse(createdAtStr)?.toUtc();
        final isFreshUnread = !isRead &&
            parsedCreated != null &&
            DateTime.now().toUtc().difference(parsedCreated).inSeconds <= 90;

        _addNotificationToFeed(
          id: (row['id'] ?? DateTime.now().millisecondsSinceEpoch).toString(),
          title: (row['title'] ?? 'إشعار جديد').toString(),
          body: (row['body'] ?? '').toString(),
          type: (row['event_type'] ?? row['type'] ?? 'general').toString(),
          orderId: row['order_id']?.toString(),
          isRead: isRead,
          createdAt: createdAtStr,
          showSystemLocal: isFreshUnread,
        );
      }
    } catch (e) {
      debugPrint('خطأ في جلب الإشعارات: $e');
    }
  }

  void listenToNotificationsRealtime() {
    try {
      if (_notificationsChannel != null) {
        unawaited(supabase.removeChannel(_notificationsChannel!));
        _notificationsChannel = null;
      }

      if (supabase.auth.currentUser == null) return;

      final role = _currentRecipientRole();
      final recipientId = _currentRecipientId();
      if (role != 'admin' && recipientId.isEmpty) {
        return;
      }

      final channelName =
          'public_notifications_${role}_${recipientId.isEmpty ? 'all' : recipientId}';

      _notificationsChannel = supabase
          .channel(channelName)
          .onPostgresChanges(
            event: PostgresChangeEvent.insert,
            schema: 'public',
            table: 'notifications',
            callback: (payload) {
              if (_isDisposed) return;
              final row = Map<String, dynamic>.from(payload.newRecord);
              if (!_doesNotificationRowBelongToCurrentUser(row)) {
                return;
              }

              _addNotificationToFeed(
                id: (row['id'] ?? DateTime.now().millisecondsSinceEpoch)
                    .toString(),
                title: (row['title'] ?? 'إشعار جديد').toString(),
                body: (row['body'] ?? '').toString(),
                type: (row['event_type'] ?? row['type'] ?? 'general').toString(),
                orderId: row['order_id']?.toString(),
                isRead: row['is_read'] == true,
                createdAt: row['created_at']?.toString() ??
                    DateTime.now().toIso8601String(),
                showSystemLocal: true,
              );
            },
          )
          .subscribe();
    } catch (e) {
      debugPrint('خطأ في Realtime الإشعارات: $e');
    }
  }

  Future<void> markNotificationAsRead(String notificationId) async {
    final idx =
        notifications.indexWhere((n) => n['id'].toString() == notificationId);
    if (idx != -1) {
      notifications[idx]['is_read'] = true;
      unawaited(_persistNotificationsToPrefs());
      _safeNotifyListeners();
    }

    if (supabase.auth.currentUser == null) return;
    try {
      final intId = int.tryParse(notificationId);
      if (intId != null) {
        await supabase
            .from('notifications')
            .update({'is_read': true})
            .eq('id', intId)
            .timeout(_fastNetworkTimeout);
      } else {
        await supabase
            .from('notifications')
            .update({'is_read': true})
            .eq('id', notificationId)
            .timeout(_fastNetworkTimeout);
      }
    } catch (_) {}
  }

  Future<void> markAllNotificationsAsRead() async {
    for (final n in notifications) {
      n['is_read'] = true;
    }
    unawaited(_persistNotificationsToPrefs());
    _safeNotifyListeners();

    if (supabase.auth.currentUser == null) return;
    try {
      final role = _currentRecipientRole();
      final recipientId = _currentRecipientId();
      if (role == 'admin') {
        await supabase
            .from('notifications')
            .update({'is_read': true})
            .eq('recipient_role', 'admin')
            .eq('is_read', false)
            .timeout(_fastNetworkTimeout);
      } else if (recipientId.isNotEmpty) {
        await supabase
            .from('notifications')
            .update({'is_read': true})
            .eq('recipient_role', role)
            .eq('recipient_id', recipientId)
            .eq('is_read', false)
            .timeout(_fastNetworkTimeout);
      }
    } catch (_) {}
  }

  Future<void> clearAllNotifications() async {
    notifications.clear();
    unawaited(_persistNotificationsToPrefs());
    _safeNotifyListeners();

    if (supabase.auth.currentUser == null) return;
    try {
      final role = _currentRecipientRole();
      final recipientId = _currentRecipientId();
      if (role == 'admin') {
        await supabase
            .from('notifications')
            .delete()
            .eq('recipient_role', 'admin')
            .timeout(_fastNetworkTimeout);
      } else if (recipientId.isNotEmpty) {
        await supabase
            .from('notifications')
            .delete()
            .eq('recipient_role', role)
            .eq('recipient_id', recipientId)
            .timeout(_fastNetworkTimeout);
      }
    } catch (_) {}
  }

  List<Map<String, dynamic>> get adminOrders {
    if (!isAdminLoggedIn) return [];
    final list = List<Map<String, dynamic>>.from(orders);
    list.sort((a, b) {
      final idA = int.tryParse(a['id'].toString()) ?? 0;
      final idB = int.tryParse(b['id'].toString()) ?? 0;
      return idB.compareTo(idA);
    });
    return list;
  }

  List<Map<String, dynamic>> get courierOrders {
    if (currentCourier == null) return [];
    final courierName =
        (currentCourier?['name'] ?? '').toString().trim().toLowerCase();
    final courierId =
        (currentCourier?['id'] ?? '').toString().trim().toLowerCase();

    return orders.where((o) {
      final assignedName = (o['assigned_courier'] ?? o['driver_name'] ?? '')
          .toString()
          .trim()
          .toLowerCase();
      final assignedId =
          (o['courier_id'] ?? '').toString().trim().toLowerCase();
      return (courierName.isNotEmpty && assignedName == courierName) ||
          (courierId.isNotEmpty && assignedId == courierId);
    }).toList();
  }

  List<Map<String, dynamic>> get customerOrders {
    final myPhone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
    if (myPhone.isEmpty) return [];

    return orders.where((o) {
      final orderPhone = _normalizePhone(o['phone']?.toString() ?? '');
      return orderPhone.isNotEmpty && orderPhone == myPhone;
    }).toList();
  }
}

class _UserMock {
  final String name;
  final String phone;
  _UserMock(this.name, this.phone);
}
