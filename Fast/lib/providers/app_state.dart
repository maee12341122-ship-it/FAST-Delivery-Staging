import 'dart:async';
import 'dart:convert';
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
import '../services/fcm_push_service.dart';
import '../services/reliable_push_service.dart';
import '../services/api_service.dart';

typedef JsonMap = Map<String, dynamic>;
typedef JsonMapNullable = Map<String, dynamic>?;
typedef JsonList = List<Map<String, dynamic>>;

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
            'available': _parseBool(p['available'], fallback: true) ? 1 : 0,
            'image_url': (p['image_url'] ?? '').toString(),
            'unit': (p['unit'] ?? 'حبة').toString(),
            'is_variable_price':
                _parseBool(p['is_variable_price'], fallback: false) ? 1 : 0,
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

  static bool _parseBool(dynamic value, {required bool fallback}) {
    if (value == null) return fallback;
    if (value is bool) return value;
    if (value is num) return value != 0;
    final s = value.toString().trim().toLowerCase();
    if (s == 'true' || s == '1' || s == 'yes') return true;
    if (s == 'false' || s == '0' || s == 'no') return false;
    return fallback;
  }
}

class AppState extends ChangeNotifier {
  final SupabaseClient supabase = Supabase.instance.client;
  final LocalStorageService _localStorage = LocalStorageService();
  final http.Client _httpClient = http.Client();

  StreamSubscription<AuthState>? _authSub;
  StreamSubscription<List<Map<String, dynamic>>>? _settingsSub;
  StreamSubscription<List<Map<String, dynamic>>>? _storeSettingsSub;
  StreamSubscription<dynamic>? _connectivitySub;
  RealtimeChannel? _ordersChannel;
  RealtimeChannel? _messagesChannel;
  RealtimeChannel? _notificationsChannel;
  RealtimeChannel? _couriersChannel;
  Timer? _ordersResyncTimer;

  static const Duration _fastNetworkTimeout = Duration(seconds: 12);
  static const Duration _authTimeout = Duration(seconds: 12);
  static const bool _useSandboxOtpProvider = false;

  static const String _supportLocalPhone = '780000000';
  static const String _supportInternationalPhone = '967780000000';
  static const String _favoritesStorageKey = 'fast_favorite_product_ids';

  bool _isDisposed = false;
  bool _isCreatingOrder = false;
  String? _lastOrderFingerprint;
  DateTime? _lastOrderSentAt;
  bool _isManualAuthInProgress = false;
  String? _activeCourierUsernameHint;
  dynamic _activeAdminRowId;
  String? _lastAttendanceCheckDateKey;
  bool? _lastAttendanceStoreOpenState;
  final List<String> _seenNotificationOrder = <String>[];
  final Set<String> _seenNotificationKeys = <String>{};
  final Map<String, DateTime> _recentDispatchTimestamps = <String, DateTime>{};
  final Map<String, DateTime> _recentOrderStatusNotifTimestamps =
      <String, DateTime>{};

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

  void _safeNotifyListeners() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    _ordersResyncTimer?.cancel();
    unawaited(_authSub?.cancel());
    unawaited(_settingsSub?.cancel());
    unawaited(_storeSettingsSub?.cancel());
    unawaited(_connectivitySub?.cancel());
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
    final cleanCode = trackingCode.trim();
    if (cleanCode.isEmpty) {
      throw Exception('يرجى إدخال رمز التتبع.');
    }
    final res = await _invokeEdgeFunction('track-order', {
      'tracking_code': cleanCode,
      'trackingCode': cleanCode,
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

  List<Map<String, double>> extractAllCoordinatesFromAddress(String? address) {
    if (address == null || address.trim().isEmpty) return const [];
    final text = address.trim();
    final results = <Map<String, double>>[];

    final patterns = <RegExp>[
      RegExp(
        r'(?:q=|@|ll=|center=|destination=)([-+]?\d{1,2}\.\d+)\s*[,،]\s*([-+]?\d{1,3}\.\d+)',
        caseSensitive: false,
      ),
      RegExp(
        r'([-+]?\d{1,2}\.\d{3,})\s*[,،]\s*([-+]?\d{1,3}\.\d{3,})',
      ),
    ];

    for (final regex in patterns) {
      for (final match in regex.allMatches(text)) {
        if (match.groupCount >= 2) {
          final a = double.tryParse(match.group(1) ?? '');
          final b = double.tryParse(match.group(2) ?? '');
          final clean = _sanitizeLatLngPair(a, b);
          if (clean != null) {
            final exists = results.any(
              (item) =>
                  (item['latitude']! - clean['latitude']!).abs() < 0.00001 &&
                  (item['longitude']! - clean['longitude']!).abs() < 0.00001,
            );
            if (!exists) {
              results.add(clean);
            }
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

  Map<String, double>? _extractCoordsAfterKeyword(String text, String keyword) {
    final idx = text.indexOf(keyword);
    if (idx == -1) return null;
    final slice = text.substring(idx + keyword.length);
    final match = RegExp(
      r'([-+]?\d{1,2}\.\d{3,})\s*[,،\s]+\s*([-+]?\d{1,3}\.\d{3,})',
    ).firstMatch(slice);
    if (match != null && match.groupCount >= 2) {
      return _sanitizeLatLngPair(
        double.tryParse(match.group(1) ?? ''),
        double.tryParse(match.group(2) ?? ''),
      );
    }
    return null;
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
    for (final kw in ['مكان الاستلام', 'الاستلام', 'من:']) {
      final found = _extractCoordsAfterKeyword(desc, kw);
      if (found != null) return found;
    }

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

    for (final kw in [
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

    final allInCombined = extractAllCoordinatesFromAddress(combinedText);
    if (allInCombined.length >= 2) return allInCombined.last;

    final addr = order['address']?.toString() ?? '';
    final inAddr = extractCoordinatesFromAddress(addr);
    if (inAddr != null) return inAddr;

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
        desc.contains('يُحدد لاحقا')) {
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
    await checkPrivacyPolicyStatus();
    await _loadFavoritesFromPrefs();
    await _loadUserSession();
    await _checkInitialSessions();
    _syncNotificationServiceContext();
    unawaited(ReliablePushService.initialize());
    await _loadSavedNotificationsForCurrentRole();
    unawaited(fetchNotificationsFromSupabase());
    unawaited(syncFcmTokenForCurrentUsers());
    await fetchStoreSettings();
    await fetchRestaurantsAndCategories();
    await fetchProductsFromSupabase();
    if (isAdminLoggedIn || currentCourier != null) {
      await fetchCouriersFromSupabase();
      listenToCouriersRealtime();
    }
    await fetchRestaurantAverages();
    await fetchCourierAverages();
    await fetchPopularStats();
    unawaited(recordVisitorVisit());
    await fetchTotalVisitorsCount();
    if (isAdminLoggedIn) {
      unawaited(fetchAdminFinancialReports());
    }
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
  }

  String _ordersSignature(List<Map<String, dynamic>> list) {
    final sortedIds = list.map((o) {
      return '${o['id']}:${o['status']}:${o['delivery_fee']}:${o['products_total']}:${o['assigned_courier']}:${o['total_price'] ?? o['total'] ?? ''}';
    }).toList()
      ..sort();
    return sortedIds.join('|');
  }

  Future<void> _silentRefreshOrders() async {
    unawaited(fetchNotificationsFromSupabase());
    try {
      final List<Map<String, dynamic>> list;
      if (isAdminLoggedIn || currentCourier != null) {
        final data = await supabase
            .from('orders')
            .select()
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
    } catch (_) {}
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

  Future<void> fetchPopularStats() async {
    final Map<String, int> prodCounts = {};
    final Map<String, int> stCounts = {};
    final Map<String, int> catCounts = {};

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

          ProductModel? matchedProduct;
          for (final p in _products) {
            final pLower = p.name.trim().toLowerCase();
            if (pLower == lowerName ||
                lowerName.contains(pLower) ||
                pLower.contains(lowerName)) {
              matchedProduct = p;
              break;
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
            for (final p in _products) {
              final pLower = p.name.trim().toLowerCase();
              if (pLower.isNotEmpty && desc.contains(pLower)) {
                bumpProduct(p, 1);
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
    for (final r in restaurantsList) {
      final rName = (r['name'] ?? r['title'] ?? '').toString().trim();
      if (rName.toLowerCase() == clean.toLowerCase()) {
        final logo = _extractLogoUrl(r);
        if (logo.isNotEmpty) return logo;
      }
    }
    for (final hp in homeProjectsList) {
      final hpName = (hp['name'] ?? hp['title'] ?? '').toString().trim();
      if (hpName.toLowerCase() == clean.toLowerCase()) {
        final logo = _extractLogoUrl(hp);
        if (logo.isNotEmpty) return logo;
      }
    }
    for (final p in products) {
      if (p.restaurantName.trim().toLowerCase() == clean.toLowerCase() &&
          p.imageUrl.trim().isNotEmpty) {
        return p.imageUrl.trim();
      }
    }
    return '';
  }

  Future<void> fetchRestaurantsAndCategories() async {
    try {
      final restRes = await supabase
          .from('restaurants')
          .select()
          .timeout(_fastNetworkTimeout);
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

      final catRes = await supabase
          .from('categories')
          .select()
          .timeout(_fastNetworkTimeout);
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
    return sections;
  }

  List<ProductModel> getProductsByCategoryOrRestaurant(String? query) {
    final List<ProductModel> base;
    if (query == null || query.isEmpty || query == 'الكل') {
      base = List<ProductModel>.from(products);
    } else {
      final normalizedQuery = query.trim().toLowerCase();
      base = products.where((p) {
        return p.category.trim().toLowerCase() == normalizedQuery ||
            p.restaurantName.trim().toLowerCase() == normalizedQuery;
      }).toList();
    }
    base.sort(
        (a, b) => getProductOrderScore(b).compareTo(getProductOrderScore(a)));
    return base;
  }

  void setSelectedCategory(String? categoryName) {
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
              .timeout(_fastNetworkTimeout);
          orders = List<Map<String, dynamic>>.from(initialData)
              .map(_normalizeOrderFinancials)
              .toList();
        }
      } else if (isAdminLoggedIn || currentCourier != null) {
        final initialData = await supabase
            .from('orders')
            .select()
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
      final prefs = await SharedPreferences.getInstance();
      hasAcceptedPrivacyPolicy = prefs.getBool('privacy_accepted') ?? false;
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في قراءة حالة سياسة الخصوصية: $e');
    }
  }

  Future<void> setPrivacyPolicyAccepted(bool accepted) async {
    try {
      final prefs = await SharedPreferences.getInstance();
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
    unawaited(_connectivitySub?.cancel());
    _connectivity.checkConnectivity().then((result) {
      if (!_isDisposed) _updateConnectionStatus(result);
    });

    _connectivitySub = _connectivity.onConnectivityChanged.listen((results) {
      if (!_isDisposed) _updateConnectionStatus(results);
    });
  }

  void _updateConnectionStatus(dynamic result) {
    final previousState = isConnectedToInternet;

    if (result is List) {
      isConnectedToInternet = !result.contains(ConnectivityResult.none);
    } else if (result is ConnectivityResult) {
      isConnectedToInternet = result != ConnectivityResult.none;
    }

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
      final response = await supabase
          .from('visitor_logs')
          .select('id')
          .timeout(_fastNetworkTimeout);
      totalVisitorsCount = (response as List).length;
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
      final response = await supabase
          .from('orders')
          .select()
          .timeout(_fastNetworkTimeout);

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
        } else if (status == 'cancelled' || status != 'cancelledByCustomer') {
          if (status == 'cancelled' || status == 'cancelledByCustomer') {
            cancelled++;
          } else {
            pending++;
          }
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
    final candidates = <String>[
      if (restaurantId != null && restaurantId.trim().isNotEmpty)
        restaurantId.trim(),
      if (restaurantId != null && restaurantId.trim().isNotEmpty)
        restaurantId.trim().toLowerCase(),
      if (restaurantName != null && restaurantName.trim().isNotEmpty)
        restaurantName.trim(),
      if (restaurantName != null && restaurantName.trim().isNotEmpty)
        restaurantName.trim().toLowerCase(),
    ];

    for (final key in candidates) {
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
          .select('order_id, target_id, rating, comment, customer_phone, created_at')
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
    final candidates = <String>[
      if (courierId != null && courierId.trim().isNotEmpty) courierId.trim(),
      if (courierId != null && courierId.trim().isNotEmpty)
        courierId.trim().toLowerCase(),
      if (courierName != null && courierName.trim().isNotEmpty)
        courierName.trim(),
      if (courierName != null && courierName.trim().isNotEmpty)
        courierName.trim().toLowerCase(),
    ];

    for (final key in candidates) {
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
    final candidates = <String>[
      if (courierId != null && courierId.trim().isNotEmpty) courierId.trim(),
      if (courierId != null && courierId.trim().isNotEmpty)
        courierId.trim().toLowerCase(),
      if (courierName != null && courierName.trim().isNotEmpty)
        courierName.trim(),
      if (courierName != null && courierName.trim().isNotEmpty)
        courierName.trim().toLowerCase(),
    ];

    for (final key in candidates) {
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
      final prefs = await SharedPreferences.getInstance();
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
      final prefs = await SharedPreferences.getInstance();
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
    if (userProfile != null && _userProfileData != null) {
      _userProfileData!['address'] = formattedAddress;
      unawaited(_persistUserSessionToPrefs(_userProfileData!));
      _safeNotifyListeners();
    }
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
    _userAddresses.add(address);
    if (_userAddresses.length == 1) {
      selectDefaultAddress(address);
    }
    unawaited(_saveUserAddressesFromPrefs());
    _safeNotifyListeners();

    final phoneStr = userProfile?['phone']?.toString() ?? '';
    if (phoneStr.isNotEmpty) {
      try {
        final cleanPhone = _normalizePhone(phoneStr);
        await supabase
            .from('customer_addresses')
            .insert({
              'customer_phone': cleanPhone,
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
    _safeNotifyListeners();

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
    _safeNotifyListeners();
  }

  Future<void> _loadUserAddressesFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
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
      final prefs = await SharedPreferences.getInstance();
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
      final prefs = await SharedPreferences.getInstance();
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

  Future<void> _notifyRatedCourierDirectly({
    required String targetId,
    required String courierName,
    required int orderId,
    required double rating,
    required String comment,
  }) async {
    try {
      final cleanTarget = targetId.trim().toLowerCase();
      final cleanName = courierName.trim().toLowerCase();
      final tokens = <String>{};

      for (final c in couriers) {
        final cId = (c['id'] ?? '').toString().trim().toLowerCase();
        final cName = (c['name'] ?? '').toString().trim().toLowerCase();
        final tok = (c['fcm_token'] ?? '').toString().trim();
        if (tok.isNotEmpty &&
            ((cleanTarget.isNotEmpty && cId == cleanTarget) ||
                (cleanTarget.isNotEmpty && cName == cleanTarget) ||
                (cleanName.isNotEmpty && cName == cleanName))) {
          tokens.add(tok);
        }
      }

      if (tokens.isNotEmpty) {
        unawaited(FcmPushService.sendRatingNotificationToCourier(
          courierTokens: tokens.toList(),
          courierName:
              courierName.trim().isNotEmpty ? courierName.trim() : targetId,
          rating: rating,
          comment: comment,
          orderId: orderId,
          courierId: targetId,
        ));
      }
    } catch (e) {
      debugPrint('تعذر إرسال إشعار التقييم المباشر للمندوب: $e');
    }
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

      final starsCount = rating.round().clamp(1, 5);
      final starsText = '${rating.toStringAsFixed(1)} ⭐';
      final reviewSnippet =
          cleanReview.isNotEmpty ? ' • ملاحظة: "$cleanReview"' : '';

      unawaited(_notifyRatedCourierDirectly(
        targetId: targetId,
        courierName: courierName,
        orderId: intOrderId,
        rating: rating,
        comment: cleanReview,
      ));

      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'courier',
        recipientId: targetId,
        title: 'تقييم جديد ⭐',
        body:
            'قيّم العميل تجربته معك بـ ($starsCount) نجوم ($starsText) على الطلب #$intOrderId$reviewSnippet.',
        eventType: 'courier_rating',
        orderId: intOrderId,
      ));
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
      if (cId == clean ||
          (cName.isNotEmpty && cName.toLowerCase() == clean.toLowerCase())) {
        if (cId.isNotEmpty) return cId;
      }
    }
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
    Map<String, String>? extraData,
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
        ? _resolveCanonicalCourierId(rawRecipientId)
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

    final dataPayload = <String, String>{
      'title': cleanTitle,
      'body': cleanBody,
      'event_type': cleanEvent,
      'type': cleanEvent,
      'target_role': cleanRole,
      'recipient_role': cleanRole,
      'recipient_type': cleanRole,
      'recipient_id': canonicalRecipientId,
      if (cleanRole == 'courier') 'courier_id': canonicalRecipientId,
      if (cleanRole == 'customer') 'customer_id': canonicalRecipientId,
      if (orderIdStr.isNotEmpty) 'order_id': orderIdStr,
      if (chatIdStr.isNotEmpty) 'chat_id': chatIdStr,
      if (extraData != null) ...extraData,
    };

    try {
      await supabase
          .from('notifications')
          .insert({
            'recipient_role': cleanRole,
            'recipient_id': canonicalRecipientId,
            'title': cleanTitle,
            'body': cleanBody,
            if (orderIdStr.isNotEmpty) 'order_id': orderIdStr,
            if (chatIdStr.isNotEmpty) 'chat_id': chatIdStr,
            'event_type': cleanEvent,
            'dedupe_key': dispatchKey,
            'additional_data': dataPayload,
            'is_read': false,
          })
          .timeout(_fastNetworkTimeout);
    } catch (e) {
      debugPrint('تعذر تسجيل الإشعار في جدول notifications: $e');
    }

    unawaited(() async {
      try {
        await supabase.functions.invoke(
          'send-push-notification',
          body: {
            'target_role': cleanRole,
            'recipient_role': cleanRole,
            'recipient_type': cleanRole,
            'recipient_id': canonicalRecipientId,
            if (cleanRole == 'courier') 'courier_id': canonicalRecipientId,
            if (cleanRole == 'customer') 'customer_id': canonicalRecipientId,
            'title': cleanTitle,
            'body': cleanBody,
            'event_type': cleanEvent,
            if (orderIdStr.isNotEmpty) 'order_id': orderIdStr,
            if (chatIdStr.isNotEmpty) 'chat_id': chatIdStr,
            'data': dataPayload,
          },
        ).timeout(const Duration(seconds: 6));
      } catch (_) {}
    }());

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
    _safeNotifyListeners();
  }

  ThemeMode get themeMode => isDarkMode ? ThemeMode.dark : ThemeMode.light;

  void setThemeMode(ThemeMode mode) {
    isDarkMode = (mode == ThemeMode.dark);
    _safeNotifyListeners();
  }

  String currentCity = 'تعز';
  void setCity(String city) {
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
              final msg = payload.newRecord;
              final sender = (msg['sender_type'] ?? '').toString().trim();
              final rawText = (msg['message_text'] ?? '').toString().trim();
              final orderId = msg['order_id']?.toString().trim() ?? '';
              if (rawText.isEmpty) return;

              if (_isChatCurrentlyOpen(orderId)) {
                return;
              }

              final myPhone =
                  _normalizePhone(userProfile?['phone']?.toString() ?? '');
              final matchedOrder = orders.firstWhere(
                (o) => o['id']?.toString() == orderId,
                orElse: () => <String, dynamic>{},
              );
              final orderPhone =
                  _normalizePhone(matchedOrder['phone']?.toString() ?? '');
              final assignedCourier =
                  (matchedOrder['assigned_courier'] ?? '').toString().trim();
              final assignedCourierId =
                  (matchedOrder['courier_id'] ?? '').toString().trim();

              if (isAdminLoggedIn && currentCourier == null) {
                if (sender != 'admin') {
                  final senderLabel =
                      sender == 'courier' ? 'المندوب' : 'العميل';
                  final preview = _formatChatNotificationPreview(rawText);
                  addLocalNotification(
                    'رسالة من $senderLabel على الطلب #$orderId 💬',
                    preview,
                    type: 'chat_message',
                    orderId: orderId,
                    persistToDb: false,
                    showSystemLocal: false,
                  );
                }
              } else if (currentCourier != null) {
                final myCourierName =
                    (currentCourier!['name'] ?? '').toString().trim();
                final myCourierId =
                    (currentCourier!['id'] ?? '').toString().trim();
                final isMyOrder = (myCourierName.isNotEmpty &&
                        assignedCourier == myCourierName) ||
                    (myCourierId.isNotEmpty &&
                        assignedCourierId == myCourierId);
                if (isMyOrder && sender != 'courier') {
                  final senderLabel =
                      sender == 'admin' ? 'الإدارة' : 'العميل';
                  final preview = _formatChatNotificationPreview(rawText);
                  addLocalNotification(
                    'رسالة من $senderLabel على الطلب #$orderId 💬',
                    preview,
                    type: 'chat_message',
                    orderId: orderId,
                    persistToDb: false,
                    showSystemLocal: false,
                  );
                }
              } else if (sender != 'customer' &&
                  myPhone.isNotEmpty &&
                  orderPhone == myPhone) {
                final senderLabel =
                    sender == 'courier' ? 'المندوب' : 'الإدارة';
                final preview = _formatChatNotificationPreview(rawText);
                addLocalNotification(
                  'رسالة من $senderLabel بخصوص الطلب #$orderId 💬',
                  preview,
                  type: 'chat_message',
                  orderId: orderId,
                  persistToDb: false,
                  showSystemLocal: false,
                );
              }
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
    final resolvedTarget = targetChat.trim().isNotEmpty
        ? targetChat.trim()
        : 'unified_order_chat';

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
          if (custPhone.isNotEmpty && resolvedTarget != 'admin_courier') {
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

        if (resolvedTarget == 'admin_courier') {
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
        } else if (resolvedTarget == 'admin_customer') {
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
        } else {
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
    if (row['is_open'] is bool) {
      storeIsOpenFlag = row['is_open'] as bool;
    } else if (row['is_open'] != null) {
      final s = row['is_open'].toString().toLowerCase().trim();
      storeIsOpenFlag = s == 'true' || s == '1' || s == 'open';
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
      unawaited(_settingsSub?.cancel());
      unawaited(_storeSettingsSub?.cancel());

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
      if (v is bool) return v;
      final s = v.toString().trim().toLowerCase();
      if (s == 'true' || s == '1' || s == 'yes') return true;
      if (s == 'false' || s == '0' || s == 'no') return false;
      return null;
    }

    final flag = parseFlag(courier['is_present_today']) ??
        parseFlag(courier['is_available_today']) ??
        parseFlag(courier['is_checked_in']) ??
        parseFlag(courier['is_online']) ??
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
      final bool staleDate =
          cDate.isNotEmpty && cDate.length >= 10 && cDate.substring(0, 10) != todayKey;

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

    for (final idStr in idsToResetInDb) {
      try {
        await supabase
            .from('couriers')
            .update({
              'status': 'busy',
              'is_present_today': false,
              'attendance_date': null,
              'last_active_date': null,
            })
            .eq('id', idStr)
            .timeout(_fastNetworkTimeout);
      } catch (_) {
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
      _safeNotifyListeners();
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

    _safeNotifyListeners();
  }

  Future<void> _persistUserSessionToPrefs(Map<String, dynamic> data) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('userPhone', (data['phone'] ?? '').toString());
    await prefs.setString('userName', (data['name'] ?? '').toString());
    await prefs.setString('userAddress', (data['address'] ?? '').toString());
    await prefs.setString('userCity', (data['city'] ?? currentCity).toString());
  }

  Future<JsonMapNullable> fetchCustomerRecordByPhone(String phone) async {
    final cleanPhone = _normalizePhone(phone);
    if (cleanPhone.isEmpty) return null;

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
    final prefs = await SharedPreferences.getInstance();
    final phone = prefs.getString('userPhone');
    final name = prefs.getString('userName');
    final address = prefs.getString('userAddress');
    final city = prefs.getString('userCity') ?? currentCity;

    if (phone != null && phone.isNotEmpty) {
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
    }
  }

  Future<void> restoreLastCustomerOrder() async {
    final prefs = await SharedPreferences.getInstance();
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
      final dbRecord = await fetchCustomerRecordByPhone(phone);
      return dbRecord != null;
    } catch (e) {
      return false;
    }
  }

  Future<JsonMap> requestOtpForPhone(String phone) async {
    final cleanPhone = _normalizePhone(phone);
    if (cleanPhone.isEmpty) {
      throw Exception('الرجاء إدخال رقم هاتف صحيح.');
    }

    final internationalPhone = '967$cleanPhone';

    JsonMapNullable existingRecord;
    try {
      existingRecord = await fetchCustomerRecordByPhone(cleanPhone);
    } catch (_) {
      existingRecord = null;
    }
    final existsInDb = existingRecord != null;
    if (existsInDb) {
      unawaited(restoreLastCustomerOrder());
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
    if (code.isEmpty) return false;
    final cleanPhone = _normalizePhone(phone);
    if (cleanPhone.isEmpty) return false;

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
    _safeNotifyListeners();
    return true;
  }

  Future<void> updateUser({String? name, String? address, String? phone}) async {
    if (_userProfileData != null) {
      if (phone != null && phone.trim().isNotEmpty) {
        _userProfileData!['phone'] = _normalizePhone(phone);
      }
      if (name != null) {
        _userProfileData!['name'] = name;
      }
      if (address != null) {
        _userProfileData!['address'] = address;
      }
    }
    await saveUserProfileDetails(
      name ?? userProfile?['name']?.toString() ?? '',
      address ?? userProfile?['address']?.toString() ?? '',
    );
  }

  Future<void> saveUserProfileDetails(String name, String address) async {
    if (userProfile != null) {
      final cleanPhone =
          _normalizePhone(userProfile!['phone']?.toString() ?? '');
      userProfile = {
        ...userProfile!,
        'name': name,
        'address': address,
        'phone': cleanPhone,
      };
      _syncNotificationServiceContext();

      unawaited(_persistUserSessionToPrefs(userProfile!));
      _safeNotifyListeners();

      unawaited(() async {
        try {
          await supabase
              .from('customers')
              .upsert({
                'phone': cleanPhone,
                'name': name,
                'address': address,
              }, onConflict: 'phone')
              .timeout(_authTimeout);

          await requestLocationAndNotificationPermissions();
          if (!isAdminLoggedIn && currentCourier == null) {
            await syncFcmTokenForCurrentUsers();
          }
        } catch (e) {
          debugPrint('خطأ في حفظ بيانات العميل: $e');
        }
      }());
    }
  }

  Future<void> logoutUser() async {
    final prevPhone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
    final prevId = userProfile?['id'];
    if (prevPhone.isNotEmpty || prevId != null) {
      await FcmPushService.clearTokenForCurrentUser(
        role: 'customer',
        rowId: prevId,
        phone: prevPhone.isNotEmpty ? prevPhone : null,
      );
    }

    userProfile = null;
    orders.clear();
    ratedCourierOrderIds.clear();
    ratedCourierOrderStars.clear();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('userPhone');
    await prefs.remove('userName');
    await prefs.remove('userAddress');
    _cartItems.clear();
    notifications = [];
    _syncNotificationServiceContext();
    listenToNotificationsRealtime();
    _safeNotifyListeners();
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
      final prefs = await SharedPreferences.getInstance();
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
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('loggedCourierId');
      await prefs.remove('courierSessionJson');
      _syncNotificationServiceContext();
      await _loadSavedNotificationsForCurrentRole();
      listenToNotificationsRealtime();
      if (userProfile != null) {
        unawaited(syncFcmTokenForCurrentUsers());
      }
      _safeNotifyListeners();
    } finally {
      _isManualAuthInProgress = false;
    }
  }

  final List<CartItemModel> _cartItems = [];
  List<CartItemModel> get cartItems => List.unmodifiable(_cartItems);

  int get totalCartItemsCount =>
      _cartItems.fold(0, (sum, item) => sum + item.quantity);
  double get totalAmount =>
      _cartItems.fold(0.0, (sum, item) => sum + (item.price * item.quantity));

  int getProductQuantityInCart(String productId) {
    final index = _cartItems.indexWhere((item) => item.id == productId);
    if (index >= 0) return _cartItems[index].quantity;
    return 0;
  }

  void addToCart(CartItemModel item) {
    final index = _cartItems.indexWhere((element) => element.id == item.id);
    if (index >= 0) {
      _cartItems[index].quantity += item.quantity;
    } else {
      _cartItems.add(item);
    }
    _safeNotifyListeners();
  }

  void addCustomOrderToCart({
    required String customName,
    required double estimatedPrice,
  }) {
    _cartItems.add(CartItemModel(
      id: 'custom_${DateTime.now().millisecondsSinceEpoch}',
      name: 'طلب خاص: $customName',
      price: estimatedPrice,
      quantity: 1,
      restaurantId: 'خدمة الطلبات الخاصة',
      imageUrl: '',
    ));
    _safeNotifyListeners();
  }

  void removeFromCart(String id) {
    _cartItems.removeWhere((item) => item.id == id);
    _safeNotifyListeners();
  }

  void updateQuantity(String id, int delta) {
    final index = _cartItems.indexWhere((item) => item.id == id);
    if (index >= 0) {
      _cartItems[index].quantity += delta;
      if (_cartItems[index].quantity <= 0) {
        _cartItems.removeAt(index);
      }
      _safeNotifyListeners();
    }
  }

  void clearCart() {
    _cartItems.clear();
    removeCoupon();
    _safeNotifyListeners();
  }

  Future<void> updateOrderStatus(String id, String status) async {
    final intId = int.tryParse(id);
    if (intId == null) {
      throw Exception('معرف الطلب غير صالح.');
    }

    final cleanStatus = status.trim();
    JsonMap updated = {};

    if (_hasConfiguredBackend) {
      try {
        final res = await ApiService.adminUpdateOrderStatus(
          _accessToken ?? '',
          intId,
          cleanStatus,
        ).timeout(_fastNetworkTimeout);
        if (res['order'] is Map) {
          updated = Map<String, dynamic>.from(res['order']);
          _upsertOrderInList(updated);
        } else {
          unawaited(fetchOrders());
        }
      } catch (_) {}
    }

    if (updated.isEmpty) {
      final row = await supabase
          .from('orders')
          .update({
            'status': cleanStatus,
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          })
          .eq('id', intId)
          .select()
          .single()
          .timeout(_fastNetworkTimeout);
      updated = Map<String, dynamic>.from(row);
      _upsertOrderInList(updated);
    }

    unawaited(fetchPopularStats());
    if (isAdminLoggedIn) {
      unawaited(fetchAdminFinancialReports());
    }
    _safeNotifyListeners();

    unawaited(() async {
      final existing = orders.firstWhere(
        (o) => o['id'].toString() == intId.toString(),
        orElse: () => <String, dynamic>{},
      );
      final custPhone = _normalizePhone(
        (updated['phone'] ?? existing['phone'] ?? '').toString(),
      );
      if (custPhone.isNotEmpty) {
        await _dispatchUnifiedPushEvent(
          recipientType: 'customer',
          recipientId: custPhone,
          title: 'تحديث طلبك #$intId',
          body: 'الحالة الجديدة: ${getArabicStatus(cleanStatus)}',
          eventType: cleanStatus,
          orderId: intId,
        );
      }
    }());
  }

  Future<void> assignOrderToCourier(String orderId, String courierId) async {
    final intOrderId = int.tryParse(orderId);
    if (intOrderId == null) {
      throw Exception('معرف الطلب غير صالح.');
    }
    final courier = await supabase
        .from('couriers')
        .select()
        .eq('id', courierId)
        .single()
        .timeout(_fastNetworkTimeout);

    final courierMap = Map<String, dynamic>.from(courier);
    if (!isStoreOpen) {
      throw Exception('المتجر مغلق حالياً، لا يمكن إسناد الطلبات.');
    }
    if (!isCourierPresentToday(courierMap)) {
      final cName = (courierMap['name'] ?? '').toString().trim();
      throw Exception(
        cName.isNotEmpty
            ? 'المندوب ($cName) غير مداوم اليوم.'
            : 'المندوب غير مداوم اليوم.',
      );
    }

    final currentOrder = orders.firstWhere(
      (o) => o['id'].toString() == orderId,
      orElse: () => <String, dynamic>{},
    );
    final currentFee =
        double.tryParse(currentOrder['delivery_fee']?.toString() ?? '0') ?? 0.0;

    final courierName = courier['name']?.toString() ?? '';
    await setOrderDeliveryFee(
      intOrderId,
      currentFee,
      courierName,
    );

    final resolvedCourierId =
        (courier['id']?.toString().trim().isNotEmpty == true)
            ? courier['id'].toString().trim()
            : courierName;
    if (resolvedCourierId.isNotEmpty) {
      unawaited(_dispatchUnifiedPushEvent(
        recipientType: 'courier',
        recipientId: resolvedCourierId,
        title: 'طلب جديد مخصص لك #$intOrderId',
        body: 'تم إسناد الطلب #$intOrderId إليك، يرجى مراجعته.',
        eventType: 'courier_assigned',
        orderId: intOrderId,
      ));
    }
  }

  Future<void> addProduct(ProductModel product) async {
    await upsertProduct(product);
  }

  Future<void> removeProduct(String id) async {
    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/admin/products/${Uri.encodeComponent(id)}/delete',
          {},
          timeout: _fastNetworkTimeout,
        );
        unawaited(fetchProductsFromSupabase());
        _safeNotifyListeners();
        return;
      } catch (_) {}
    }

    await supabase
        .from('products')
        .delete()
        .eq('id', id)
        .timeout(_fastNetworkTimeout);
    unawaited(fetchProductsFromSupabase());
    _safeNotifyListeners();
  }

  Future<void> upsertProduct(ProductModel product) async {
    final payload = {
      'id': product.id.isEmpty
          ? 'prod_${DateTime.now().millisecondsSinceEpoch}'
          : product.id,
      'name': product.name.trim(),
      'description': product.description.trim(),
      'restaurant_name': product.restaurantName.trim(),
      'price': product.price,
      'category': product.category,
      'sub_category': product.subCategory.trim(),
      'available': product.available,
      'image_url': product.imageUrl,
      'unit': product.unit,
      'is_variable_price': product.isVariablePrice,
    };

    if (_hasConfiguredBackend) {
      try {
        await _postBackend(
          '/api/admin/products/upsert',
          payload,
          timeout: _fastNetworkTimeout,
        );
        unawaited(fetchProductsFromSupabase());
        _safeNotifyListeners();
        return;
      } catch (_) {}
    }

    await supabase
        .from('products')
        .upsert(payload)
        .timeout(_fastNetworkTimeout);
    unawaited(fetchProductsFromSupabase());
    _safeNotifyListeners();
  }

  List<ProductModel> _products = [];
  List<ProductModel> get products => List.unmodifiable(_products);
  set products(List<ProductModel> value) {
    _products = List<ProductModel>.from(value);
  }

  Future<void> fetchProductsFromSupabase() async {
    try {
      final response = await supabase
          .from('products')
          .select()
          .timeout(_fastNetworkTimeout);
      final mapped = response.map((p) {
        return ProductModel(
          id: p['id'].toString(),
          name: p['name'] ?? '',
          description: p['description'] ?? '',
          restaurantName: p['restaurant_name'] ?? 'متجر عام',
          price: double.tryParse(p['price'].toString()) ?? 0.0,
          category: p['category'] ?? 'المطاعم',
          subCategory: p['sub_category']?.toString().trim() ?? '',
          available: p['available'] ?? true,
          imageUrl: p['image_url'] ?? '',
          unit: p['unit'] ?? 'حبة',
          isVariablePrice: p['is_variable_price'] ?? false,
        );
      }).toList();
      _products = mapped;

      unawaited(_localStorage.cacheProducts(response));
      unawaited(fetchPopularStats());
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('خطأ في جلب المنتجات: $e');
      final localProducts = await _localStorage.getCachedProducts();
      if (localProducts.isNotEmpty) {
        _products = localProducts;
        _safeNotifyListeners();
      }
    }
  }

  List<Map<String, dynamic>> notifications = [];

  int get unreadNotificationsCount =>
      notifications.where((n) => n['is_read'] != true).length;

  String _currentRecipientRole() {
    if (isAdminLoggedIn && currentCourier == null) return 'admin';
    if (currentCourier != null) return 'courier';
    return 'customer';
  }

  String _currentRecipientId() {
    if (isAdminLoggedIn && currentCourier == null) {
      return (_activeAdminRowId ?? 'admin').toString().trim();
    }
    if (currentCourier != null) {
      return (currentCourier?['id'] ??
              currentCourier?['auth_user_id'] ??
              currentCourier?['name'] ??
              '')
          .toString()
          .trim();
    }
    return _normalizePhone(userProfile?['phone']?.toString() ?? '');
  }

  String _notificationsStorageKey() {
    final role = _currentRecipientRole();
    final recipientId = _currentRecipientId();
    if (role == 'admin') {
      return 'fast_notifications_admin_${recipientId.isNotEmpty ? recipientId : "default"}';
    }
    if (role == 'courier') {
      return 'fast_notifications_courier_${recipientId.isNotEmpty ? recipientId : "default"}';
    }
    if (recipientId.isNotEmpty) {
      return 'fast_notifications_customer_$recipientId';
    }
    return 'fast_notifications_guest';
  }

  String _buildNotificationDedupeKey(Map<String, dynamic> notif) {
    final existing = notif['dedupe_key']?.toString().trim() ?? '';
    if (existing.isNotEmpty) return existing;
    final role = (notif['recipient_role'] ?? _currentRecipientRole()).toString();
    final recId = (notif['recipient_id'] ?? _currentRecipientId()).toString();
    final orderId = (notif['order_id'] ?? '').toString().trim();
    final eventType =
        (notif['event_type'] ?? notif['type'] ?? '').toString().trim();
    final eventGroup = _canonicalEventGroup(eventType);
    if (orderId.isNotEmpty &&
        eventGroup.isNotEmpty &&
        eventGroup != 'chat_message' &&
        eventGroup != 'general' &&
        eventGroup != 'push') {
      return '$role|$recId|$orderId|$eventGroup';
    }
    final title = (notif['title'] ?? '').toString().trim();
    final body = (notif['body'] ?? '').toString().trim();
    return '$role|$recId|$orderId||$title|$body';
  }

  bool _isDuplicateNotification(Map<String, dynamic> notif) {
    final key = _buildNotificationDedupeKey(notif);
    if (_seenNotificationKeys.contains(key)) return true;
    final idStr = notif['id']?.toString().trim() ?? '';
    if (idStr.isNotEmpty &&
        notifications.any((n) => n['id']?.toString().trim() == idStr)) {
      return true;
    }
    return false;
  }

  void _registerSeenNotificationKey(Map<String, dynamic> notif) {
    final key = _buildNotificationDedupeKey(notif);
    if (key.isEmpty) return;
    if (_seenNotificationKeys.contains(key)) return;

    _seenNotificationKeys.add(key);
    _seenNotificationOrder.add(key);

    while (_seenNotificationOrder.length > 300) {
      final oldest = _seenNotificationOrder.removeAt(0);
      _seenNotificationKeys.remove(oldest);
    }
  }

  Map<String, dynamic> _normalizeNotificationItem(Map<String, dynamic> raw) {
    final map = Map<String, dynamic>.from(raw);
    map['is_read'] = map['is_read'] == true;
    final rawTime = map['created_at'] ?? map['time'];
    if (rawTime is DateTime) {
      map['time'] = rawTime;
      map['created_at'] = rawTime.toIso8601String();
    } else if (rawTime is String && rawTime.trim().isNotEmpty) {
      final parsed = DateTime.tryParse(rawTime);
      if (parsed != null) {
        map['time'] = parsed;
      }
    }
    return map;
  }

  Future<void> fetchNotificationsFromSupabase() async {
    _syncNotificationServiceContext();
    final role = _currentRecipientRole();
    final recipientId = _currentRecipientId();
    if (recipientId.isEmpty && role != 'admin') return;

    try {
      var query = supabase
          .from('notifications')
          .select()
          .eq('recipient_role', role);

      if (role == 'customer' && recipientId.isNotEmpty) {
        final clean = _normalizePhone(recipientId);
        if (clean.isNotEmpty) {
          query = query.or(
            'recipient_id.eq.$clean,recipient_id.eq.+967$clean,recipient_id.eq.0$clean',
          );
        } else {
          query = query.eq('recipient_id', recipientId);
        }
      } else if (role == 'courier' && recipientId.isNotEmpty) {
        final courierName = (currentCourier?['name'] ?? '').toString().trim();
        if (courierName.isNotEmpty && courierName != recipientId) {
          query = query.or(
            'recipient_id.eq.$recipientId,recipient_id.eq.$courierName',
          );
        } else {
          query = query.eq('recipient_id', recipientId);
        }
      } else if (role != 'admin' && recipientId.isNotEmpty) {
        query = query.eq('recipient_id', recipientId);
      }

      final rows = await query
          .order('created_at', ascending: false)
          .limit(100)
          .timeout(_fastNetworkTimeout);

      final normalized = <Map<String, dynamic>>[];
      final seenInBatch = <String>{};

      for (final row in rows) {
        final item = _normalizeNotificationItem(Map<String, dynamic>.from(row));
        final key = _buildNotificationDedupeKey(item);
        if (seenInBatch.contains(key)) continue;
        seenInBatch.add(key);
        _registerSeenNotificationKey(item);
        normalized.add(item);
      }

      notifications = normalized;
      await _persistNotificationsForCurrentRole();
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('تعذر جلب الإشعارات من Supabase: $e');
      await _loadSavedNotificationsForCurrentRole();
    }
  }

  Future<void> markNotificationAsRead(Map<String, dynamic> notif) async {
    final id = notif['id']?.toString().trim() ?? '';
    final key = _buildNotificationDedupeKey(notif);
    var changed = false;

    for (final item in notifications) {
      final sameId = id.isNotEmpty && item['id']?.toString().trim() == id;
      final sameKey = _buildNotificationDedupeKey(item) == key;
      if (sameId || sameKey) {
        if (item['is_read'] != true) {
          item['is_read'] = true;
          item['read_at'] = DateTime.now().toIso8601String();
          changed = true;
        }
      }
    }

    if (changed) {
      await _persistNotificationsForCurrentRole();
      _safeNotifyListeners();
    }

    if (id.isNotEmpty) {
      try {
        await supabase
            .from('notifications')
            .update({
              'is_read': true,
              'read_at': DateTime.now().toUtc().toIso8601String(),
            })
            .eq('id', id)
            .timeout(_fastNetworkTimeout);
      } catch (e) {
        debugPrint('تعذر تحديث حالة القراءة في Supabase: $e');
      }
    }
  }

  Future<void> markAllNotificationsAsRead() async {
    final role = _currentRecipientRole();
    final recipientId = _currentRecipientId();
    var changed = false;

    for (final item in notifications) {
      if (item['is_read'] != true) {
        item['is_read'] = true;
        item['read_at'] = DateTime.now().toIso8601String();
        changed = true;
      }
    }

    if (changed) {
      await _persistNotificationsForCurrentRole();
      _safeNotifyListeners();
    }

    try {
      var query = supabase
          .from('notifications')
          .update({
            'is_read': true,
            'read_at': DateTime.now().toUtc().toIso8601String(),
          })
          .eq('recipient_role', role)
          .eq('is_read', false);

      if (role != 'admin' && recipientId.isNotEmpty) {
        query = query.eq('recipient_id', recipientId);
      }

      await query.timeout(_fastNetworkTimeout);
    } catch (e) {
      debugPrint('تعذر تحديث الكل كمقروء في Supabase: $e');
    }
  }

  void listenToNotificationsRealtime() {
    try {
      if (_notificationsChannel != null) {
        unawaited(supabase.removeChannel(_notificationsChannel!));
      }

      _syncNotificationServiceContext();
      final role = _currentRecipientRole();
      final recipientId = _currentRecipientId();

      _notificationsChannel = supabase
          .channel('public_notifications_realtime_${role}_$recipientId')
          .onPostgresChanges(
            event: PostgresChangeEvent.insert,
            schema: 'public',
            table: 'notifications',
            callback: (payload) {
              if (_isDisposed) return;
              final row = Map<String, dynamic>.from(payload.newRecord);
              final rowRole = (row['recipient_role'] ?? '').toString().trim();
              final rowRecipientId =
                  (row['recipient_id'] ?? '').toString().trim();

              if (!_matchesActiveRecipient(rowRole, rowRecipientId)) return;

              final normalized = _normalizeNotificationItem(row);
              final orderIdStr =
                  (normalized['order_id'] ?? '').toString().trim();
              final eventGroup = _canonicalEventGroup(
                (normalized['event_type'] ?? '').toString(),
              );
              final isChatEvent = eventGroup == 'chat_message';
              final isOpenChat =
                  isChatEvent && _isChatCurrentlyOpen(orderIdStr);

              if (isOpenChat) {
                normalized['is_read'] = true;
              }

              if (_isDuplicateNotification(normalized)) return;
              if (!isChatEvent &&
                  _isRecentOrderEventNotified(role, orderIdStr, eventGroup)) {
                _registerSeenNotificationKey(normalized);
                return;
              }

              _registerSeenNotificationKey(normalized);
              notifications.insert(0, normalized);
              unawaited(_persistNotificationsForCurrentRole());

              if (isOpenChat) {
                final notifId = normalized['id']?.toString().trim() ?? '';
                if (notifId.isNotEmpty) {
                  unawaited(markNotificationAsRead(normalized));
                }
                _safeNotifyListeners();
                return;
              }

              final notifTitle = (normalized['title'] ?? '').toString().trim();
              final notifBody = (normalized['body'] ?? '').toString().trim();
              if (notifTitle.isNotEmpty || notifBody.isNotEmpty) {
                final systemDedupeKey = !isChatEvent &&
                        orderIdStr.isNotEmpty &&
                        eventGroup.isNotEmpty &&
                        eventGroup != 'general' &&
                        eventGroup != 'push'
                    ? 'order_event|$role|$orderIdStr|$eventGroup'
                    : 'chat_or_general|$role|$orderIdStr|${notifTitle.hashCode}|${notifBody.hashCode}';
                unawaited(NotificationService.showLocalNotification(
                  notifTitle.isNotEmpty ? notifTitle : 'إشعار جديد 🔔',
                  notifBody,
                  payload: orderIdStr.isNotEmpty ? orderIdStr : null,
                  dedupeKey: systemDedupeKey,
                ));
              }

              _safeNotifyListeners();
            },
          )
          .subscribe();
    } catch (e) {
      debugPrint('خطأ في Realtime الإشعارات: $e');
    }
  }

  Future<void> _persistNotificationsForCurrentRole() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = _notificationsStorageKey();
      final trimmed = notifications.take(100).map((item) {
        final copy = Map<String, dynamic>.from(item);
        if (copy['time'] is DateTime) {
          copy['time'] = (copy['time'] as DateTime).toIso8601String();
        }
        return copy;
      }).toList();
      await prefs.setString(key, jsonEncode(trimmed));
    } catch (e) {
      debugPrint('تعذر حفظ الإشعارات محلياً: $e');
    }
  }

  Future<void> _loadSavedNotificationsForCurrentRole() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = _notificationsStorageKey();
      final raw = prefs.getString(key);
      if (raw == null || raw.trim().isEmpty) {
        notifications = [];
        _safeNotifyListeners();
        return;
      }
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        final loaded = <Map<String, dynamic>>[];
        for (final entry in decoded) {
          if (entry is Map) {
            final map = _normalizeNotificationItem(
              Map<String, dynamic>.from(entry),
            );
            _registerSeenNotificationKey(map);
            loaded.add(map);
          }
        }
        notifications = loaded;
        _safeNotifyListeners();
      }
    } catch (e) {
      debugPrint('تعذر استرجاع الإشعارات المحفوظة: $e');
    }
  }

  void recordExternalPushNotification({
    required String title,
    required String body,
    Map<String, dynamic>? data,
  }) {
    final cleanTitle = title.trim().isNotEmpty ? title.trim() : 'إشعار جديد 🔔';
    final cleanBody = body.trim();
    if (cleanTitle.isEmpty && cleanBody.isEmpty) return;

    _syncNotificationServiceContext();
    final targetRole = (data?['target_role'] ??
            data?['recipient_role'] ??
            data?['recipient_type'] ??
            '')
        .toString()
        .trim()
        .toLowerCase();
    final targetId = (data?['recipient_id'] ??
            data?['courier_id'] ??
            data?['customer_id'] ??
            '')
        .toString()
        .trim();

    if (targetRole.isNotEmpty &&
        !_matchesActiveRecipient(targetRole, targetId)) {
      return;
    }

    final currentRole = _currentRecipientRole();
    final orderId =
        (data?['order_id'] ?? data?['related_id'] ?? data?['orderId'])
            ?.toString()
            .trim();
    final eventType =
        (data?['type'] ?? data?['event_type'] ?? 'push').toString();
    final isOpenChat = _canonicalEventGroup(eventType) == 'chat_message' &&
        orderId != null &&
        _isChatCurrentlyOpen(orderId);

    final item = _normalizeNotificationItem({
      'recipient_role': currentRole,
      'recipient_id': _currentRecipientId(),
      'title': cleanTitle,
      'body': cleanBody,
      'time': DateTime.now(),
      'created_at': DateTime.now().toIso8601String(),
      'type': eventType,
      'event_type': eventType,
      'is_read': isOpenChat,
      if (orderId != null && orderId.isNotEmpty) 'order_id': orderId,
      if (data != null && data.isNotEmpty) 'additionalData': data,
    });

    if (_isDuplicateNotification(item)) return;
    _registerSeenNotificationKey(item);
    notifications.insert(0, item);
    unawaited(_persistNotificationsForCurrentRole());
    _safeNotifyListeners();
  }

  String _normalizePhone(String phone) {
    var clean = phone.replaceAll(RegExp(r'[^0-9+]'), '');
    if (clean.startsWith('+967')) {
      clean = clean.substring(4);
    } else if (clean.startsWith('+')) {
      clean = clean.substring(1);
    }
    if (clean.startsWith('00967')) {
      clean = clean.substring(5);
    }
    if (clean.startsWith('0')) {
      clean = clean.substring(1);
    }
    if (clean.startsWith('967') && clean.length > 9) {
      clean = clean.substring(3);
    }
    return clean;
  }

  List<Map<String, dynamic>> get customerOrders {
    final phoneStr = userProfile?['phone']?.toString() ?? '';
    if (phoneStr.isEmpty) {
      return [];
    }
    final myPhone = _normalizePhone(phoneStr);

    return orders.where((o) {
      final orderPhone = _normalizePhone(o['phone']?.toString() ?? '');
      return orderPhone.isNotEmpty && orderPhone == myPhone;
    }).toList();
  }

  void addNotification(String title, String body) {
    addLocalNotification(title, body);
  }

  void addLocalNotification(
    String title,
    String body, {
    String? type,
    String? orderId,
    bool showSystemLocal = false,
    bool persistToDb = false,
  }) {
    final now = DateTime.now();
    _syncNotificationServiceContext();
    final currentRole = _currentRecipientRole();
    final cleanOrderId = orderId?.trim() ?? '';
    final cleanType = (type ?? 'general').trim();
    final eventGroup = _canonicalEventGroup(cleanType);
    final isChatEvent = eventGroup == 'chat_message';
    final isOpenChat = isChatEvent && _isChatCurrentlyOpen(cleanOrderId);

    final item = _normalizeNotificationItem({
      'recipient_role': currentRole,
      'recipient_id': _currentRecipientId(),
      'title': title.trim(),
      'body': body.trim(),
      'time': now,
      'created_at': now.toIso8601String(),
      'type': cleanType,
      'event_type': cleanType,
      'is_read': isOpenChat,
      if (cleanOrderId.isNotEmpty) 'order_id': cleanOrderId,
    });

    if (_isDuplicateNotification(item)) return;
    if (!isChatEvent &&
        cleanOrderId.isNotEmpty &&
        eventGroup.isNotEmpty &&
        eventGroup != 'general' &&
        _isRecentOrderEventNotified(currentRole, cleanOrderId, eventGroup)) {
      _registerSeenNotificationKey(item);
      return;
    }

    _registerSeenNotificationKey(item);
    notifications.insert(0, item);
    unawaited(_persistNotificationsForCurrentRole());

    if (persistToDb) {
      unawaited(_dispatchUnifiedPushEvent(
        recipientType: currentRole,
        recipientId: _currentRecipientId(),
        title: title.trim(),
        body: body.trim(),
        eventType: cleanType,
        orderId: cleanOrderId.isNotEmpty ? cleanOrderId : null,
      ));
    }

    if (showSystemLocal && !isOpenChat) {
      final systemDedupeKey = !isChatEvent &&
              cleanOrderId.isNotEmpty &&
              eventGroup.isNotEmpty &&
              eventGroup != 'general'
          ? 'order_event|$currentRole|$cleanOrderId|$eventGroup'
          : 'chat_or_general|$currentRole|$cleanOrderId|${title.trim().hashCode}|${body.trim().hashCode}';
      unawaited(NotificationService.showLocalNotification(
        title.trim(),
        body.trim(),
        payload: cleanOrderId.isNotEmpty ? cleanOrderId : null,
        dedupeKey: systemDedupeKey,
      ));
    }
    _safeNotifyListeners();
  }

  void _upsertOrderInList(Map rawOrder) {
    final orderMap = _normalizeOrderFinancials(rawOrder);
    final idStr = orderMap['id']?.toString() ?? '';
    final trackStr = orderMap['tracking_code']?.toString() ?? '';

    orders.removeWhere((o) {
      final oId = o['id']?.toString() ?? '';
      final oTrack = o['tracking_code']?.toString() ?? '';
      final sameId = idStr.isNotEmpty && oId == idStr;
      final sameTrack = trackStr.isNotEmpty && oTrack == trackStr;
      return sameId || sameTrack;
    });

    orders.add(orderMap);
    _sortOrders();
  }

  void _sortOrders() {
    orders.sort((a, b) {
      final timeA = DateTime.tryParse(a['created_at']?.toString() ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0);
      final timeB = DateTime.tryParse(b['created_at']?.toString() ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0);
      if (timeA != timeB) {
        return timeB.compareTo(timeA);
      }
      final idA = int.tryParse(a['id']?.toString() ?? '0') ?? 0;
      final idB = int.tryParse(b['id']?.toString() ?? '0') ?? 0;
      return idB.compareTo(idA);
    });
  }

  void listenToOrdersRealtime() {
    unawaited(_initOrdersRealtime());
  }

  Future<void> _initOrdersRealtime() async {
    try {
      if (_ordersChannel != null) {
        await supabase.removeChannel(_ordersChannel!);
        _ordersChannel = null;
      }

      if (isAdminLoggedIn || currentCourier != null) {
        final initialData = await supabase
            .from('orders')
            .select()
            .timeout(_fastNetworkTimeout);
        orders = List<Map<String, dynamic>>.from(initialData)
            .map(_normalizeOrderFinancials)
            .toList();
        _sortOrders();
        unawaited(fetchPopularStats());
        if (isAdminLoggedIn) {
          unawaited(fetchAdminFinancialReports());
        }
        _safeNotifyListeners();

        _ordersChannel = supabase
            .channel('public_orders_realtime_staff')
            .onPostgresChanges(
              event: PostgresChangeEvent.all,
              schema: 'public',
              table: 'orders',
              callback: (payload) {
                if (_isDisposed) return;
                if (payload.eventType == PostgresChangeEvent.insert) {
                  _upsertOrderInList(payload.newRecord);
                } else if (payload.eventType == PostgresChangeEvent.update) {
                  _upsertOrderInList(
                    _normalizeOrderFinancials(payload.newRecord),
                  );
                } else if (payload.eventType == PostgresChangeEvent.delete) {
                  orders.removeWhere((o) =>
                      o['id'].toString() ==
                      payload.oldRecord['id'].toString());
                }

                unawaited(fetchPopularStats());
                if (isAdminLoggedIn) {
                  unawaited(fetchAdminFinancialReports());
                }
                _safeNotifyListeners();
              },
            )
            .subscribe();
      } else {
        final myPhone = _normalizePhone(userProfile?['phone']?.toString() ?? '');
        if (myPhone.isEmpty) return;

        orders = await _fetchCustomerOrdersScoped();
        _sortOrders();
        _safeNotifyListeners();

        _ordersChannel = supabase
            .channel('public_orders_realtime_customer_$myPhone')
            .onPostgresChanges(
              event: PostgresChangeEvent.all,
              schema: 'public',
              table: 'orders',
              filter: PostgresChangeFilter(
                type: PostgresChangeFilterType.eq,
                column: 'phone',
                value: myPhone,
              ),
              callback: (payload) {
                if (_isDisposed) return;
                if (payload.eventType == PostgresChangeEvent.insert) {
                  _upsertOrderInList(payload.newRecord);
                } else if (payload.eventType == PostgresChangeEvent.update) {
                  _upsertOrderInList(
                    _normalizeOrderFinancials(payload.newRecord),
                  );
                } else if (payload.eventType == PostgresChangeEvent.delete) {
                  orders.removeWhere((o) =>
                      o['id'].toString() ==
                      payload.oldRecord['id'].toString());
                }
                _safeNotifyListeners();
              },
            )
            .subscribe();
      }
    } catch (e) {
      debugPrint('خطأ في Realtime الطلبات: $e');
    }
  }

  bool isRestaurantOrder(Map order) {
    if (order['is_restaurant'] == true) return true;
    final restName = order['restaurant_name']?.toString().trim() ?? '';
    final restId = order['restaurant_id']?.toString().trim() ?? '';
    return restId.isNotEmpty ||
        (restName.isNotEmpty &&
            restName != 'متجر عام' &&
            restName != 'خدمة الطلبات الخاصة');
  }

  Future<void> createOrder({
    required String customerName,
    required String phone,
    required String address,
    required String itemsDesc,
    required double productsTotal,
    required String paymentMethod,
    required String paymentAccount,
    double? latitude,
    double? longitude,
    String? notes,
  }) async {
    if (_isCreatingOrder) {
      throw Exception('جاري إرسال طلبك الحالي، يرجى الانتظار قليلاً...');
    }
    _isCreatingOrder = true;

    try {
      if (!isStoreOpen) {
        throw Exception(
            'عذراً، التطبيق مغلق حالياً (أوقات الدوام من $startHour:00 إلى $endHour:00). لا يمكن استقبال طلبات جديدة.');
      }

      if (_cartItems.isEmpty) {
        throw Exception('السلة فارغة، يرجى إضافة منتجات قبل تأكيد الطلب.');
      }

      final normalizedPhone = _normalizePhone(phone);
      if (normalizedPhone.isEmpty || normalizedPhone.length < 9) {
        throw Exception('رقم الهاتف غير صالح، يرجى التحقق من بيانات حسابك.');
      }

      final cleanName = customerName.trim().isNotEmpty
          ? customerName.trim()
          : (userProfile?['name']?.toString().trim() ?? 'عميل');
      final cleanAddress = address.trim();
      if (cleanAddress.length < 3) {
        throw Exception('الرجاء إدخال عنوان توصيل واضح ومفصل.');
      }

      final extractedCoords = extractCoordinatesFromAddress(cleanAddress);
      final resolvedLat = latitude ?? extractedCoords?['latitude'];
      final resolvedLng = longitude ?? extractedCoords?['longitude'];

      final now = DateTime.now();
      final fingerprint =
          '$normalizedPhone|$cleanAddress|${itemsDesc.trim()}|${productsTotal.toStringAsFixed(0)}';
      if (_lastOrderFingerprint == fingerprint &&
          _lastOrderSentAt != null &&
          now.difference(_lastOrderSentAt!).inSeconds < 20) {
        final remaining = 20 - now.difference(_lastOrderSentAt!).inSeconds;
        throw Exception(
          'تم إرسال نفس الطلب للتو، يرجى الانتظار $remaining ثانية قبل إعادة المحاولة.',
        );
      }

      final clientRequestKey =
          'req_${DateTime.now().microsecondsSinceEpoch}_$normalizedPhone';

      final itemsPayload = _cartItems.map((cartItem) {
        final isCustom = cartItem.id.startsWith('custom_');
        return <String, dynamic>{
          'product_id': cartItem.id,
          'name': cartItem.name,
          'quantity': cartItem.quantity,
          'is_custom': isCustom,
          if (isCustom || cartItem.price > 0) 'unit_price': cartItem.price,
        };
      }).toList();

      JsonMap order = {};
      var trackingCode = '';
      String? lastBackendError;

      if (_hasConfiguredBackend) {
        try {
          final responseData = await ApiService.createOrder(
            items: itemsPayload,
            address: cleanAddress,
            notes: (notes ?? itemsDesc).trim(),
            customerName: cleanName,
            phone: normalizedPhone,
            couponCode: activeCouponCode,
            paymentMethod: paymentMethod,
            paymentAccount: paymentAccount,
            clientRequestKey: clientRequestKey,
            token: _accessToken,
          ).timeout(const Duration(seconds: 25));

          if (responseData['order'] is Map) {
            order = Map<String, dynamic>.from(responseData['order']);
            trackingCode = (responseData['tracking_code'] ??
                    order['tracking_code'] ??
                    '')
                .toString()
                .trim();
          }
        } catch (e) {
          lastBackendError = e.toString().replaceAll('Exception: ', '');
          debugPrint('تعذر إنشاء الطلب عبر Node.js، التحويل إلى Edge Function: $e');
        }
      }

      if (order.isEmpty) {
        final netProductsTotal =
            (productsTotal - couponDiscountAmount).clamp(0.0, double.infinity);

        final edgePayload = <String, dynamic>{
          'customer_name': cleanName,
          'phone': normalizedPhone,
          'address': cleanAddress,
          'items': itemsPayload,
          'items_description': itemsDesc.trim(),
          'items_desc': itemsDesc.trim(),
          'products_total': netProductsTotal,
          'payment_method': paymentMethod.trim(),
          'payment_account': paymentAccount.trim(),
          'notes': (notes ?? itemsDesc).trim(),
          'client_request_key': clientRequestKey,
          if (activeCouponCode != null && activeCouponCode!.isNotEmpty)
            'coupon_code': activeCouponCode,
          if (resolvedLat != null) 'latitude': resolvedLat,
          if (resolvedLng != null) 'longitude': resolvedLng,
        };

        try {
          final edgeRes = await _invokeEdgeFunction(
            'create-order',
            edgePayload,
            timeout: const Duration(seconds: 25),
          );
          if (edgeRes['order'] is Map) {
            order = Map<String, dynamic>.from(edgeRes['order']);
          } else if (edgeRes['id'] != null ||
              edgeRes['tracking_code'] != null) {
            order = Map<String, dynamic>.from(edgeRes);
          }
          trackingCode =
              (edgeRes['tracking_code'] ?? order['tracking_code'] ?? '')
                  .toString()
                  .trim();
        } catch (edgeErr) {
          final cleanEdgeErr =
              edgeErr.toString().replaceAll('Exception: ', '');
          throw Exception(
            cleanEdgeErr.isNotEmpty
                ? cleanEdgeErr
                : (lastBackendError ?? 'تعذر الاتصال بالخادم لإنشاء الطلب.'),
          );
        }
      }

      if (order.isEmpty && trackingCode.isEmpty) {
        throw Exception(
          lastBackendError ??
              'لم يستجب الخادم بتأكيد الطلب، يرجى التحقق من الإنترنت والمحاولة مرة أخرى.',
        );
      }

      _lastOrderFingerprint = fingerprint;
      _lastOrderSentAt = DateTime.now();

      final orderId = order['id'];
      final hasUnpriced = orderHasUnpricedItems(order) ||
          itemsDesc.contains('يحدد لاحقاً') ||
          itemsDesc.contains('يحدد لاحقا');

      lastOrderTrackingCode = trackingCode.isNotEmpty ? trackingCode : null;
      userProfile = {
        ...?_userProfileData,
        'phone': normalizedPhone,
        'name': cleanName,
        'city': currentCity,
        'address': cleanAddress,
      };
      _syncNotificationServiceContext();

      if (order.isNotEmpty) {
        if (trackingCode.isNotEmpty) {
          order['tracking_code'] = trackingCode;
        }
        _upsertOrderInList(order);
      }

      _cartItems.clear();
      removeCoupon();

      addLocalNotification(
        'تم استلام الطلب #${orderId ?? ''}',
        hasUnpriced
            ? 'طلبك بانتظار تحديد رسوم التوصيل من المشرف، ثم سيقوم المندوب بتسعير المنتجات وإرسال إجمالي الطلب إليك.'
            : 'طلبك بانتظار مراجعة المشرف وتحديد رسوم التوصيل.',
        type: 'new_order',
        orderId: orderId?.toString(),
        showSystemLocal: true,
        persistToDb: false,
      );
      _safeNotifyListeners();

      unawaited(() async {
        await _persistUserSessionToPrefs(userProfile!);
        if (!isAdminLoggedIn && currentCourier == null) {
          await syncFcmTokenForCurrentUsers();
        }
        final prefs = await SharedPreferences.getInstance();
        if (orderId != null) {
          await prefs.setString('fast_last_order_id', orderId.toString());
        }
        if (trackingCode.isNotEmpty) {
          await prefs.setString('fast_last_tracking_code', trackingCode);
        }
        if (order.isEmpty) {
          await fetchOrders();
        }
        await fetchPopularStats();
        if (isAdminLoggedIn) {
          await fetchAdminFinancialReports();
        }

        await _dispatchUnifiedPushEvent(
          recipientType: 'admin',
          recipientId: 'all',
          title: 'طلب جديد #${orderId ?? ''}',
          body: 'طلب من $cleanName ($normalizedPhone) بانتظار التسعير.',
          eventType: 'new_order',
          orderId: orderId,
        );
      }());
    } catch (e) {
      debugPrint('خطأ أثناء إرسال الطلب: $e');
      rethrow;
    } finally {
      _isCreatingOrder = false;
    }
  }

  Future<void> setOrderDeliveryFee(
    dynamic orderId,
    double fee,
    String courierName,
  ) async {
    try {
      final intOrderId = int.tryParse(orderId.toString());
      if (intOrderId == null) {
        throw Exception('معرف الطلب غير صالح.');
      }

      if (!isStoreOpen) {
        throw Exception('المتجر مغلق حالياً، لا يمكن إسناد الطلبات.');
      }

      final double cleanFee = fee > 0 ? fee : 0.0;
      final cleanCourierName =
          courierName.trim().isEmpty ? 'مندوب عام' : courierName.trim();

      Map<String, dynamic>? matchedCourierRow;
      for (final c in couriers) {
        if ((c['name'] ?? '').toString().trim().toLowerCase() ==
            cleanCourierName.toLowerCase()) {
          matchedCourierRow = c;
          break;
        }
      }

      String? matchedCourierId = matchedCourierRow?['id']?.toString().trim();

      if ((matchedCourierId == null || matchedCourierId.isEmpty) &&
          cleanCourierName != 'مندوب عام') {
        try {
          final cRow = await supabase
              .from('couriers')
              .select()
              .ilike('name', cleanCourierName)
              .limit(1)
              .maybeSingle()
              .timeout(_fastNetworkTimeout);
          if (cRow != null) {
            matchedCourierRow = Map<String, dynamic>.from(cRow);
            if (cRow['id'] != null) {
              matchedCourierId = cRow['id'].toString().trim();
            }
          }
        } catch (_) {}
      }

      if (cleanCourierName != 'مندوب عام' &&
          matchedCourierRow != null &&
          !isCourierPresentToday(matchedCourierRow)) {
        throw Exception('المندوب ($cleanCourierName) غير مداوم اليوم.');
      }

      final existing = orders.firstWhere(
        (o) => o['id'].toString() == intOrderId.toString(),
        orElse: () => <String, dynamic>{},
      );
      final bool hasUnpriced = orderHasUnpricedItems(existing);
      final double prodTotal = getOrderProductsTotal(existing);
      final double grandTotal = prodTotal + cleanFee;

      final String targetStatus =
          hasUnpriced ? 'waitingCourierApproval' : 'pricingSentToCustomer';
      final String adminMsg = hasUnpriced
          ? 'تم تحديد رسوم التوصيل (${cleanFee.toStringAsFixed(0)} ر.ي) وإرسال الطلب مباشرة للمندوب لتسعير المنتجات.'
          : 'تم تحديد رسوم التوصيل (${cleanFee.toStringAsFixed(0)} ر.ي)، بانتظار موافقتك.';

      JsonMap updatedOrder = {};

      if (_hasConfiguredBackend && !hasUnpriced) {
        try {
          final responseData = await ApiService.adminPricingOrder(
            _accessToken ?? '',
            intOrderId,
            cleanFee,
            cleanCourierName,
            courierId: matchedCourierId,
          ).timeout(_fastNetworkTimeout);

          if (responseData['order'] is Map) {
            updatedOrder = Map<String, dynamic>.from(responseData['order']);
          }
        } catch (_) {}
      }

      if (updatedOrder.isEmpty) {
        final updateData = <String, dynamic>{
          'delivery_fee': cleanFee,
          'assigned_courier': cleanCourierName,
          'driver_name': cleanCourierName,
          if (matchedCourierId != null && matchedCourierId.isNotEmpty)
            'courier_id': matchedCourierId,
          'status': targetStatus,
          'is_fee_sent': !hasUnpriced,
          'products_total': prodTotal,
          'total_price': grandTotal,
          'total_amount': grandTotal,
          'admin_message': adminMsg,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        };

        final row = await supabase
            .from('orders')
            .update(updateData)
            .eq('id', intOrderId)
            .select()
            .single()
            .timeout(_fastNetworkTimeout);

        updatedOrder = Map<String, dynamic>.from(row);
      }

      if (updatedOrder.isNotEmpty) {
        _upsertOrderInList(updatedOrder);
      } else {
        unawaited(fetchOrders());
      }

      if (isAdminLoggedIn) {
        unawaited(fetchAdminFinancialReports());
      }
      _safeNotifyListeners();

      unawaited(() async {
        final courierRecipient =
            (matchedCourierId != null && matchedCourierId.isNotEmpty)
                ? matchedCourierId
                : cleanCourierName;

        if (hasUnpriced) {
          if (courierRecipient.isNotEmpty && courierRecipient != 'مندوب عام') {
            await _dispatchUnifiedPushEvent(
              recipientType: 'courier',
              recipientId: courierRecipient,
              title: 'طلب جديد لتسعير المنتجات #$intOrderId 🛒',
              body:
                  'تم تحديد رسوم التوصيل (${cleanFee.toStringAsFixed(0)} ر.ي). يرجى إدخال سعر المنتجات وإرساله للعميل.',
              eventType: 'courier_assigned',
              orderId: intOrderId,
            );
          }
        } else {
          final custPhone = _normalizePhone(
            (updatedOrder['phone'] ?? existing['phone'] ?? '').toString(),
          );
          if (custPhone.isNotEmpty) {
            await _dispatchUnifiedPushEvent(
              recipientType: 'customer',
              recipientId: custPhone,
              title: 'تم تحديد سعر التوصيل للطلب #$intOrderId',
              body:
                  'رسوم التوصيل: ${cleanFee.toStringAsFixed(0)} ر.ي | الإجمالي: ${grandTotal.toStringAsFixed(0)} ر.ي. يرجى تأكيد الطلب.',
              eventType: 'pricing_sent',
              orderId: intOrderId,
            );
          }
        }
      }());
    } catch (e) {
      debugPrint('خطأ في تحديد رسوم التوصيل: $e');
      throw Exception('تعذر تحديد رسوم التوصيل: $e');
    }
  }

  Future<void> _submitCustomerOrderAction(dynamic orderId, String action) async {
    final intOrderId = int.tryParse(orderId.toString());
    if (intOrderId == null) {
      throw Exception('معرف الطلب غير صالح.');
    }

    final existingOrder = orders.firstWhere(
      (o) => o['id'].toString() == intOrderId.toString(),
      orElse: () => <String, dynamic>{},
    );
    final currentOrderStatus =
        (existingOrder['status'] ?? '').toString().trim();
    final bool isApprovingFinalPrice = action == 'approve' &&
        (currentOrderStatus == 'finalPricingSentToCustomer' ||
            currentOrderStatus == 'final_pricing_sent_to_customer');

    final newStatus = action == 'approve'
        ? (isApprovingFinalPrice ? 'onTheWay' : 'approvedByCustomer')
        : 'cancelledByCustomer';
    final statusMessage = action == 'approve'
        ? (isApprovingFinalPrice
            ? 'وافق العميل على السعر النهائي (المنتجات + التوصيل)، المندوب في طريقه للتسليم'
            : 'وافق العميل على رسوم التوصيل، الطلب بانتظار المندوب')
        : 'ألغى العميل الطلب';

    final orderTrackingCode =
        (existingOrder['tracking_code'] ?? lastOrderTrackingCode ?? '')
            .toString()
            .trim();
    final customerPhone = _normalizePhone(
      (existingOrder['phone'] ?? userProfile?['phone'] ?? '').toString(),
    );

    JsonMap updatedMap = {};

    if (_hasConfiguredBackend && !isApprovingFinalPrice) {
      try {
        final responseData = await _postBackend(
          '/api/orders/$intOrderId/customer-action',
          {'action': action},
          timeout: _fastNetworkTimeout,
        );

        if (responseData['order'] is Map) {
          updatedMap = Map<String, dynamic>.from(responseData['order']);
          _upsertOrderInList(updatedMap);
        }
      } catch (_) {}
    }

    if (updatedMap.isEmpty) {
      final edgeRes = await _invokeEdgeFunction('customer-order-action', {
        'order_id': intOrderId,
        'action': action,
        'status': newStatus,
        'admin_message': statusMessage,
        if (orderTrackingCode.isNotEmpty) 'tracking_code': orderTrackingCode,
        if (customerPhone.isNotEmpty) 'phone': customerPhone,
      });

      if (edgeRes['order'] is Map) {
        updatedMap = Map<String, dynamic>.from(edgeRes['order']);
        _upsertOrderInList(updatedMap);
      } else {
        final optimistic = <String, dynamic>{
          ...existingOrder,
          'id': intOrderId,
          'status': newStatus,
          'admin_message': statusMessage,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        };
        updatedMap = optimistic;
        _upsertOrderInList(optimistic);
      }
    }

    if (isAdminLoggedIn) {
      unawaited(fetchAdminFinancialReports());
    }
    _safeNotifyListeners();

    unawaited(() async {
      final existing = orders.firstWhere(
        (o) => o['id'].toString() == intOrderId.toString(),
        orElse: () => <String, dynamic>{},
      );
      final courierTarget = (updatedMap['courier_id'] ??
              existing['courier_id'] ??
              updatedMap['assigned_courier'] ??
              existing['assigned_courier'] ??
              '')
          .toString()
          .trim();
      if (action == 'approve' &&
          courierTarget.isNotEmpty &&
          courierTarget != 'لم يتم التعيين') {
        await _dispatchUnifiedPushEvent(
          recipientType: 'courier',
          recipientId: courierTarget,
          title: isApprovingFinalPrice
              ? 'وافق العميل على السعر النهائي للطلب #$intOrderId ✅'
              : 'وافق العميل على رسوم التوصيل للطلب #$intOrderId',
          body: isApprovingFinalPrice
              ? 'الطلب #$intOrderId جاهز للتسليم مباشرة.'
              : 'الطلب #$intOrderId جاهز لقبولك وتوصيله.',
          eventType: isApprovingFinalPrice
              ? 'final_price_approved_by_customer'
              : 'approved_by_customer',
          orderId: intOrderId,
        );
      } else if (action != 'approve') {
        await _dispatchUnifiedPushEvent(
          recipientType: 'admin',
          recipientId: 'all',
          title: 'ألغى العميل الطلب #$intOrderId',
          body: 'قام العميل بإلغاء الطلب #$intOrderId.',
          eventType: 'cancelled_by_customer',
          orderId: intOrderId,
        );
      }
    }());
  }

  Future<void> customerApprovePricing(dynamic orderId) async {
    await _submitCustomerOrderAction(orderId, 'approve');
    addLocalNotification(
      'تأكيد الطلب',
      'تم تأكيد السعر وإرسال الطلب للمندوب',
      type: 'approved_by_customer',
      orderId: orderId?.toString(),
      showSystemLocal: false,
      persistToDb: false,
    );
  }

  Future<void> customerConfirmOrder(dynamic orderId) async {
    await customerApprovePricing(orderId);
  }

  Future<void> customerCancelOrder(dynamic orderId) async {
    await _submitCustomerOrderAction(orderId, 'cancel');
    addLocalNotification(
      'إلغاء الطلب',
      'تم إلغاء الطلب بناءً على طلبك',
      type: 'cancelled_by_customer',
      orderId: orderId?.toString(),
      showSystemLocal: false,
      persistToDb: false,
    );
  }

  Future<void> _submitCourierOrderAction(dynamic orderId, String action) async {
    if (currentCourier == null) {
      throw Exception('جلسة المندوب غير صالحة.');
    }

    final intOrderId = int.tryParse(orderId.toString());
    if (intOrderId == null) {
      throw Exception('معرف الطلب غير صالح.');
    }

    final String newStatus;
    if (action == 'accept') {
      newStatus = 'acceptedByCourier';
    } else if (action == 'reject') {
      newStatus = 'rejectedByCourier';
    } else if (action == 'arrived') {
      newStatus = 'arrivedToCustomer';
    } else if (action == 'on_the_way') {
      newStatus = 'onTheWay';
    } else {
      newStatus = 'delivered';
    }

    final existingOrder = orders.firstWhere(
      (o) => o['id'].toString() == intOrderId.toString(),
      orElse: () => <String, dynamic>{},
    );

    JsonMap updatedMap = {};

    if (_hasConfiguredBackend) {
      try {
        final responseData = await ApiService.courierUpdateOrderStatus(
          _accessToken ?? '',
          intOrderId,
          newStatus,
        ).timeout(_fastNetworkTimeout);

        if (responseData['order'] is Map) {
          updatedMap = Map<String, dynamic>.from(responseData['order']);
          _upsertOrderInList(updatedMap);
        }
      } catch (_) {}
    }

    if (updatedMap.isEmpty) {
      final edgeRes = await _invokeEdgeFunction('courier-update-order', {
        'order_id': intOrderId,
        'action': action,
        'status': newStatus,
        'courier_id': (currentCourier?['id'] ?? '').toString(),
        'courier_name': (currentCourier?['name'] ?? '').toString(),
        if (newStatus == 'delivered') 'payment_status': 'collected',
      });

      if (edgeRes['order'] is Map) {
        updatedMap = Map<String, dynamic>.from(edgeRes['order']);
        _upsertOrderInList(updatedMap);
      } else {
        final optimistic = <String, dynamic>{
          ...existingOrder,
          'id': intOrderId,
          'status': newStatus,
          if (newStatus == 'delivered') 'payment_status': 'collected',
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        };
        updatedMap = optimistic;
        _upsertOrderInList(optimistic);
      }
    }

    unawaited(fetchPopularStats());
    if (isAdminLoggedIn) {
      unawaited(fetchAdminFinancialReports());
    }
    _safeNotifyListeners();

    unawaited(() async {
      final existing = orders.firstWhere(
        (o) => o['id'].toString() == intOrderId.toString(),
        orElse: () => <String, dynamic>{},
      );
      final custPhone = _normalizePhone(
        (updatedMap['phone'] ?? existing['phone'] ?? '').toString(),
      );
      if (custPhone.isNotEmpty) {
        await _dispatchUnifiedPushEvent(
          recipientType: 'customer',
          recipientId: custPhone,
          title: 'تحديث طلبك #$intOrderId',
          body: 'الحالة الجديدة: ${getArabicStatus(newStatus)}',
          eventType: newStatus,
          orderId: intOrderId,
        );
      }

      if (newStatus == 'rejectedByCourier' || newStatus == 'delivered') {
        await _dispatchUnifiedPushEvent(
          recipientType: 'admin',
          recipientId: 'all',
          title: 'تحديث من المندوب على الطلب #$intOrderId',
          body: 'الحالة الجديدة: ${getArabicStatus(newStatus)}',
          eventType: newStatus,
          orderId: intOrderId,
        );
      }
    }());
  }

  Future<void> courierRespondToOrder(dynamic orderId, bool accepted) async {
    await _submitCourierOrderAction(orderId, accepted ? 'accept' : 'reject');
  }

  Future<void> courierStartDelivery(dynamic orderId) async {
    await _submitCourierOrderAction(orderId, 'on_the_way');
  }

  Future<void> courierUpdateArrival(dynamic orderId) async {
    await _submitCourierOrderAction(orderId, 'arrived');
  }

  Future<void> courierSubmitProductsPrice(
    dynamic orderId,
    double variableProductsPrice, {
    double? fixedProductsPrice,
  }) async {
    if (currentCourier == null) {
      throw Exception('جلسة المندوب غير صالحة.');
    }
    final intOrderId = int.tryParse(orderId.toString());
    if (intOrderId == null) {
      throw Exception('معرف الطلب غير صالح.');
    }
    if (variableProductsPrice <= 0) {
      throw Exception('الرجاء إدخال سعر صحيح للمنتجات أكبر من صفر.');
    }

    final existing = orders.firstWhere(
      (o) => o['id'].toString() == intOrderId.toString(),
      orElse: () => <String, dynamic>{},
    );

    double baseFixedSubtotal = fixedProductsPrice ?? 0.0;
    if (fixedProductsPrice == null) {
      try {
        final itemRows = await supabase
            .from('order_items')
            .select('quantity, unit_price, price')
            .eq('order_id', intOrderId)
            .timeout(_fastNetworkTimeout);
        var sumFixed = 0.0;
        for (final row in itemRows) {
          final qty = int.tryParse(row['quantity']?.toString() ?? '1') ?? 1;
          final unitP = _parseNum(row['unit_price'] ?? row['price']);
          if (unitP > 0) {
            sumFixed += unitP * (qty > 0 ? qty : 1);
          }
        }
        baseFixedSubtotal = sumFixed;
      } catch (_) {
        final status = (existing['status'] ?? '').toString().trim();
        if (status != 'finalPricingSentToCustomer' &&
            status != 'final_pricing_sent_to_customer') {
          baseFixedSubtotal = getOrderProductsTotal(existing);
        }
      }
    }

    final double deliveryFee = getOrderDeliveryFee(existing);
    final double totalProducts =
        (baseFixedSubtotal > 0 ? baseFixedSubtotal : 0.0) +
            variableProductsPrice;
    final double grandTotal = totalProducts + deliveryFee;
    final String adminMsg =
        'سعر المنتجات: ${totalProducts.toStringAsFixed(0)} ر.ي + رسوم التوصيل: ${deliveryFee.toStringAsFixed(0)} ر.ي = الإجمالي: ${grandTotal.toStringAsFixed(0)} ر.ي (بانتظار موافقتك).';

    final edgeRes = await _invokeEdgeFunction('courier-update-order', {
      'order_id': intOrderId,
      'action': 'submit_pricing',
      'status': 'finalPricingSentToCustomer',
      'courier_id': (currentCourier?['id'] ?? '').toString(),
      'courier_name': (currentCourier?['name'] ?? '').toString(),
      'products_total': totalProducts,
      'variable_products_price': variableProductsPrice,
      'total_price': grandTotal,
      'total_amount': grandTotal,
      'admin_message': adminMsg,
    });

    JsonMap updatedMap;
    if (edgeRes['order'] is Map) {
      updatedMap = Map<String, dynamic>.from(edgeRes['order']);
    } else {
      updatedMap = <String, dynamic>{
        ...existing,
        'id': intOrderId,
        'products_total': totalProducts,
        'total_price': grandTotal,
        'total_amount': grandTotal,
        'status': 'finalPricingSentToCustomer',
        'admin_message': adminMsg,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      };
    }

    _upsertOrderInList(updatedMap);
    if (isAdminLoggedIn) {
      unawaited(fetchAdminFinancialReports());
    }
    _safeNotifyListeners();

    unawaited(() async {
      final custPhone = _normalizePhone(
        (updatedMap['phone'] ?? existing['phone'] ?? '').toString(),
      );
      if (custPhone.isNotEmpty) {
        await _dispatchUnifiedPushEvent(
          recipientType: 'customer',
          recipientId: custPhone,
          title: 'تفاصيل سعر الطلب #$intOrderId 💰',
          body:
              'سعر المنتجات: ${totalProducts.toStringAsFixed(0)} ر.ي | رسوم التوصيل: ${deliveryFee.toStringAsFixed(0)} ر.ي | الإجمالي: ${grandTotal.toStringAsFixed(0)} ر.ي. يرجى الموافقة.',
          eventType: 'final_pricing_sent',
          orderId: intOrderId,
        );
      }
    }());
  }

  Future<void> markOrderDelivered(dynamic orderId) async {
    await _submitCourierOrderAction(orderId, 'delivered');
    addLocalNotification(
      'تم تسليم الطلب',
      'تم تأكيد استلام المبلغ النقدي عند التسليم',
      type: 'delivered',
      orderId: orderId?.toString(),
      showSystemLocal: false,
      persistToDb: false,
    );
  }
}

class _UserMock {
  final String name;
  final String phone;
  _UserMock(this.name, this.phone);
}
