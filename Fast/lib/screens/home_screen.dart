import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:flutter/services.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:latlong2/latlong.dart';
import '../providers/app_state.dart';
import '../models/cart_item_model.dart';
import '../models/product_model.dart';
import '../services/fcm_push_service.dart';
import '../widgets/fast_app_logo.dart';
import '../widgets/empty_state_widget.dart';
import '../widgets/curved_order_tracking_widget.dart';
import 'order_time_helper.dart';
import 'auth/phone_auth_screen.dart';
import 'chat_screen.dart';
import 'customer/edit_profile_screen.dart';
import 'customer/favorites_screen.dart';
import 'customer/addresses_screen.dart';
import 'customer/map_location_screen.dart';
import 'notifications_screen.dart';
import 'order_tracking_screen.dart';
import 'customer/custom_delivery_screen.dart';
import 'admin_screen.dart';
import 'courier_screen.dart';
import '../utils/order_text_utils.dart';
import '../utils/constants.dart';
import '../widgets/otp_confirm_dialog.dart';

String formatUnifiedOrderCode(dynamic rawOrderId, {bool isAdmin = false}) {
  final cleanId = (rawOrderId ?? '').toString().trim();
  if (cleanId.isEmpty) return 'طلب';

  const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  int hash = 2166136261;
  for (final codeUnit in cleanId.codeUnits) {
    hash ^= codeUnit;
    hash = (hash * 16777619) & 0x7fffffff;
  }

  final buf = StringBuffer();
  int current = hash;
  for (int i = 0; i < 4; i++) {
    buf.write(chars[current % chars.length]);
    current ~/= chars.length;
    if (current == 0) current = hash + (i + 1) * 31;
  }

  final unifiedCode = buf.toString();
  if (isAdmin) {
    return '#$unifiedCode (#$cleanId)';
  }
  return '#$unifiedCode';
}

class _MultiItemDraftEntry {
  final TextEditingController nameController;
  final TextEditingController detailsController;

  _MultiItemDraftEntry({String name = '', String details = ''})
      : nameController = TextEditingController(text: name),
        detailsController = TextEditingController(text: details);

  void dispose() {
    nameController.dispose();
    detailsController.dispose();
  }
}

class HomeScreen extends StatefulWidget {
  final int initialTabIndex;
  const HomeScreen({super.key, this.initialTabIndex = 0});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with SingleTickerProviderStateMixin {
  int _currentIndex = 0;

  // تبويبات تم بناؤها فعلياً: التبويب الرئيسي دائماً، وبقية التبويبات تُبنى
  // عند أول زيارة فقط (بدل بناء الأربعة دفعة واحدة عند فتح التطبيق).
  final Set<int> _builtTabs = <int>{0};

  Widget _lazyTab(int index, Widget Function() builder) {
    _builtTabs.add(_currentIndex);
    return _builtTabs.contains(index) ? builder() : const SizedBox.shrink();
  }
  String selectedCategory = 'الكل';
  String? selectedRestaurantName;
  String selectedStoreSubCategory = 'الكل';

  final Map<String, double> _restaurantAvgRatings = {};
  final Map<String, int> _restaurantRatingCounts = {};
  final Map<String, double> _productAvgRatings = {};
  final Map<String, int> _productRatingCounts = {};
  bool _isLoadingRatings = false;
  bool _isInitialFetching = true;

  // حالة التحقق من صلاحيات المشرف أو المندوب لرقم الحساب الحالي
  String? _detectedStaffRole; // 'admin' | 'courier' | null
  Map<String, dynamic>? _detectedCourierRecord;
  // المندوب قد يكون أيضاً مشرفاً بنفس الرقم (أو يدخل باسم مستخدم)؛ نتتبع صلاحية
  // المندوب بشكل مستقل حتى لا يُخفيها كشف المشرف.
  bool _staffIsCourier = false;
  Map<String, dynamic>? _courierExtraRecord;
  bool _courierProbeInFlight = false;
  DateTime? _lastCourierProbeAt;
  String _lastCheckedStaffPhone = '';

  late Future<List<dynamic>> _promoBannersFuture;
  late final PageController _promoPageController;

  Timer? _searchDebounce;
  String _debouncedSearchQuery = '';
  Timer? _popupHideTimer;

  final ScrollController _shopScrollController = ScrollController();
  final ScrollController _otherOrdersScrollController = ScrollController();
  bool _showScrollToTop = false;
  bool _isPrivacyDialogOpen = false;
  bool _isPricingDialogShowing = false;
  String _lastCheckedOrdersSignature = '';

  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  bool _isSearching = false;
  String _searchScope = 'all';

  final TextEditingController _customItemNameController = TextEditingController();
  final TextEditingController _customItemPriceController = TextEditingController();
  final TextEditingController _customItemNotesController = TextEditingController();

  final List<_MultiItemDraftEntry> _multiItemEntries = [
    _MultiItemDraftEntry(),
  ];

  final _nameController = TextEditingController();
  final _phoneController = TextEditingController();
  final _addressDescriptionController = TextEditingController();
  LatLng? _selectedDeliveryLatLng;

  String _selectedPaymentMethod = 'cash';
  bool _isSubmittingCheckout = false;
  final Set<String> _shownPricingDialogs = {};

  late AnimationController _popupAnimController;
  late Animation<double> _popupScaleAnimation;
  int _previousUnreadCount = 0;
  bool _showPopupBadge = false;
  String _latestNotificationText = 'إشعار جديد!';

  AppState? _observedAppState;
  bool _postFrameSyncScheduled = false;
  String _lastSyncedProfileSignature = '';

  static const String _supportPhoneDisplay = '775145534';
  static const String _supportPhoneIntl = '967775145534';
  static const String _karimiAccountNumber = '2655872';

  static const List<String> _defaultGiftStores = [
    'شغف',
    'فلاورز',
    'دار التحف والهدايا',
    'قصر التحف والهدايا',
  ];

  static const List<Map<String, String>> _categoriesConfig = [
    {
      'title': 'الكل',
      'image': 'https://images.unsplash.com/photo-1513104890138-7c749659a591',
      'category': 'الكل'
    },
    {
      'title': 'المطاعم',
      'image': 'https://images.unsplash.com/photo-1555396273-367ea4eb4db5',
      'category': 'المطاعم'
    },
    {
      'title': 'البقالات',
      'image': 'https://images.unsplash.com/photo-1542838132-92c53300491e',
      'category': 'البقالات'
    },
    {
      'title': 'مشاريع منزلية',
      'image': 'https://images.unsplash.com/photo-1556910103-1c02745aae4d',
      'category': 'مشاريع منزلية'
    },
    {
      'title': 'الحلويات',
      'image': 'https://images.unsplash.com/photo-1551024709-8f23befc6f87',
      'category': 'حلويات ومعجنات'
    },
    {
      'title': 'خضروات',
      'image': 'https://images.unsplash.com/photo-1610348725531-843dff563e2c',
      'category': 'الخضار والفواكه'
    },
    {
      'title': 'الصيدلية',
      'image': 'https://images.unsplash.com/photo-1584308666744-24d5c474f2ae',
      'category': 'الصيدلية الآمنة'
    },
    {
      'title': 'هدايا واكسسوارات',
      'image': 'https://images.unsplash.com/photo-1513519245088-0e12902e5a38',
      'category': 'هدايا واكسسوارات'
    },
    {
      'title': 'أخرى',
      'image': 'https://images.unsplash.com/photo-1526367460882-16d124185750',
      'category': 'طلبات أخرى'
    },
  ];

  Color _accent(AppState appState) =>
      appState.isDarkMode ? Colors.amber : const Color(0xFF0D47A1);

  void _toggleDarkModeSafe(AppState appState, bool targetDark) {
    try {
      final dynamic dyn = appState;
      dyn.toggleDarkMode(targetDark);
      return;
    } catch (_) {}
    try {
      final dynamic dyn = appState;
      dyn.setDarkMode(targetDark);
      return;
    } catch (_) {}
    try {
      final dynamic dyn = appState;
      dyn.isDarkMode = targetDark;
    } catch (_) {}
  }

  Future<void> _logoutCustomerSafe(AppState appState) async {
    try {
      await Supabase.instance.client.auth.signOut();
    } catch (_) {}
    try {
      final dynamic dyn = appState;
      final res = dyn.logoutCustomer();
      if (res is Future) await res;
    } catch (_) {}
    try {
      final dynamic dyn = appState;
      final res = dyn.logout();
      if (res is Future) await res;
    } catch (_) {}
    try {
      final dynamic dyn = appState;
      dyn.clearCart();
    } catch (_) {}
  }

  String _normalizeYemenDigits(String phone) {
    // تحويل الأرقام العربية/الفارسية (٠-٩) إلى لاتينية قبل التنظيف، وإلا يُحذف
    // الرقم كله فلا يُتعرّف على المندوب إذا حُفظ هاتفه بأرقام عربية.
    const arabicIndic = '٠١٢٣٤٥٦٧٨٩';
    const persian = '۰۱۲۳۴۵۶۷۸۹';
    final sb = StringBuffer();
    for (final ch in phone.split('')) {
      final a = arabicIndic.indexOf(ch);
      final p = persian.indexOf(ch);
      sb.write(a != -1 ? '$a' : (p != -1 ? '$p' : ch));
    }
    var d = sb.toString().replaceAll(RegExp(r'[^0-9]'), '');
    if (d.startsWith('00967') && d.length > 9) d = d.substring(5);
    if (d.startsWith('967') && d.length > 9) d = d.substring(3);
    if (d.startsWith('0') && d.length > 9) d = d.substring(1);
    return d.trim();
  }

  bool _isValidYemenMobileDigits(String digits) {
    final normalized = _normalizeYemenDigits(digits);
    return RegExp(r'^(77|78|73|71|70)\d{7}$').hasMatch(normalized);
  }

  DateTime? _lastStaffCheckAt;
  bool _staffCheckInFlight = false;

  /// مطابقة رقمين بعد تنظيفهما من أي بادئة أو مسافات أو رموز.
  bool _samePhoneDigits(dynamic a, String normalizedOther) {
    final left = _normalizeYemenDigits((a ?? '').toString());
    return left.isNotEmpty && left == normalizedOther;
  }

  /// يعيد الفحص من الصفحة الشخصية بعد 30 ثانية على الأقل من الفحص السابق،
  /// حتى يظهر زر المندوب فور إضافة رقمه في جدول المندوبين بدون إعادة تثبيت.
  void _scheduleStaffRecheck(AppState appState) {
    if (_detectedStaffRole != null || _staffCheckInFlight) return;
    final last = _lastStaffCheckAt;
    if (last != null &&
        DateTime.now().difference(last) < const Duration(seconds: 30)) {
      return;
    }
    _lastCheckedStaffPhone = '';
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_checkStaffRoleForPhone(appState));
    });
  }

  /// التحقق مما إذا كان رقم الحساب الحالي مسجلاً كمشرف أو مندوب
  Future<void> _checkStaffRoleForPhone(AppState appState) async {
    final rawPhone = (appState.userProfile?['phone'] ?? '').toString().trim();
    final normPhone = _normalizeYemenDigits(rawPhone);

    if (normPhone.isEmpty) {
      if (_lastCheckedStaffPhone.isNotEmpty || _detectedStaffRole != null) {
        _lastCheckedStaffPhone = '';
        _detectedCourierRecord = null;
        if (mounted) setState(() => _detectedStaffRole = null);
      }
      return;
    }

    if (_staffCheckInFlight) return;
    if (normPhone == _lastCheckedStaffPhone) return;

    if (appState.isAdminLoggedIn) {
      _lastCheckedStaffPhone = normPhone;
      if (mounted) {
        setState(() {
          _detectedStaffRole = 'admin';
          _detectedCourierRecord = null;
        });
      }
      return;
    }

    if (appState.currentCourier != null) {
      _lastCheckedStaffPhone = normPhone;
      if (mounted) {
        setState(() {
          _detectedStaffRole = 'courier';
          _detectedCourierRecord =
              Map<String, dynamic>.from(appState.currentCourier!);
        });
      }
      return;
    }

    _staffCheckInFlight = true;
    _lastStaffCheckAt = DateTime.now();
    // لا نخزّن الرقم كـ "تم فحصه" إلا بعد نجاح الاستعلامات، حتى لا يُحفظ
    // فشل الشبكة أو الصلاحيات كأنه نتيجة نهائية.
    bool hadQueryError = false;

    try {
      final plusPhone = '+967$normPhone';
      final zeroPhone = '0$normPhone';
      final intlPhone = '967$normPhone';

      // 1. فحص جدول المشرفين / الإداريين في Supabase
      for (final tableName in ['admins', 'users']) {
        try {
          // نطلب أعمدة محددة فقط (بدون password_hash أو fcm_token) حتى لا تنتقل
          // بيانات حساسة إلى الجهاز.
          final rows = await Supabase.instance.client
              .from(tableName)
              .select(tableName == 'admins' ? 'id,phone' : 'id,phone,role')
              .or('phone.eq.$normPhone,phone.eq.$plusPhone,phone.eq.$zeroPhone,phone.eq.$intlPhone')
              .limit(3);
          if (rows.isNotEmpty) {
            final isAdminRow = rows.any((r) {
              if (tableName == 'admins') return true;
              final role =
                  (r['role'] ?? r['user_role'] ?? r['type'] ?? '')
                      .toString()
                      .toLowerCase()
                      .trim();
              return role == 'admin' ||
                  role == 'supervisor' ||
                  role == 'مشرف' ||
                  r['is_admin'] == true;
            });
            if (isAdminRow) {
              _lastCheckedStaffPhone = normPhone;
              if (mounted) {
                setState(() {
                  _detectedStaffRole = 'admin';
                  _detectedCourierRecord = null;
                });
              }
              return;
            }
          }
        } catch (_) {
          hadQueryError = true;
        }
      }

      // 2.أ فحص المندوب عبر دالة قاعدة البيانات الآمنة detect_staff_by_phone.
      // جدول couriers محمي بـ RLS ولا يقرؤه العميل العادي مباشرة، فكان زر
      // دخول المندوب لا يظهر. إن لم تكن الدالة منشورة نكمل بالفحص المباشر أدناه.
      try {
        final dynamic rpcRes = await Supabase.instance.client
            .rpc('detect_staff_by_phone', params: {'p_phone': normPhone});
        Map<String, dynamic>? rpcCourier;
        if (rpcRes is Map) {
          rpcCourier = Map<String, dynamic>.from(rpcRes);
        } else if (rpcRes is List && rpcRes.isNotEmpty && rpcRes.first is Map) {
          rpcCourier = Map<String, dynamic>.from(rpcRes.first as Map);
        }
        final rpcStatus =
            (rpcCourier?['status'] ?? '').toString().trim().toLowerCase();
        if (rpcCourier != null &&
            rpcCourier['id'] != null &&
            rpcStatus != 'disabled' &&
            rpcStatus != 'suspended' &&
            rpcStatus != 'banned') {
          _lastCheckedStaffPhone = normPhone;
          // الدالة قد ترجع role = admin أو courier؛ الافتراضي مندوب للتوافق.
          final bool rpcIsAdmin =
              (rpcCourier['role'] ?? 'courier').toString().trim().toLowerCase() ==
                  'admin';
          if (mounted) {
            setState(() {
              _detectedStaffRole = rpcIsAdmin ? 'admin' : 'courier';
              _detectedCourierRecord = rpcIsAdmin ? null : rpcCourier;
            });
          }
          return;
        }
      } catch (_) {
        // الدالة غير منشورة بعد: لا يُعد ذلك خطأ، نتابع بالفحص المباشر.
      }

      // 2. فحص جدول المندوبين: نبحث بجزء من الرقم ثم نطابق الأرقام المنظّفة
      // محلياً، فيعمل حتى لو كان الرقم محفوظاً بمسافات أو برمز الدولة.
      try {
        final rows = await Supabase.instance.client
            .from('couriers')
            .select('id,delivery_man_id,username,name,phone,status')
            .ilike('phone', '%$normPhone%')
            .limit(10);
        Map<String, dynamic>? matched;
        for (final r in rows) {
          if (_samePhoneDigits(r['phone'], normPhone)) {
            matched = Map<String, dynamic>.from(r);
            break;
          }
        }
        if (matched != null) {
          _lastCheckedStaffPhone = normPhone;
          if (mounted) {
            setState(() {
              _detectedStaffRole = 'courier';
              _detectedCourierRecord = matched;
            });
          }
          return;
        }
      } catch (_) {
        hadQueryError = true;
      }

      if (!hadQueryError) {
        _lastCheckedStaffPhone = normPhone;
      }
      if (mounted && (_detectedStaffRole != null || _detectedCourierRecord != null)) {
        setState(() {
          _detectedStaffRole = null;
          _detectedCourierRecord = null;
        });
      }
    } finally {
      _staffCheckInFlight = false;
    }
  }

  /// كشف صلاحية المندوب بثلاث طرق مستقلة عن كشف المشرف:
  /// 1) مندوب سجّل دخوله فعلاً (اسم مستخدم/كلمة مرور) → appState.currentCourier
  /// 2) جلسة مصادقة حالية مرتبطة بمندوب (دالة detect_courier_for_session)
  /// 3) رقم الهاتف (دالة detect_staff_by_phone) حتى لو كان الرقم لمشرف أيضاً
  Future<void> _probeCourierCapability(AppState appState) async {
    if (_courierProbeInFlight) return;
    _courierProbeInFlight = true;
    _lastCourierProbeAt = DateTime.now();
    try {
      Map<String, dynamic>? found;

      final logged = appState.currentCourier;
      if (logged != null &&
          (logged['status'] ?? '').toString().toLowerCase() != 'disabled') {
        found = Map<String, dynamic>.from(logged);
      }

      final client = Supabase.instance.client;
      if (found == null && client.auth.currentSession != null) {
        try {
          final res = await client
              .rpc('detect_courier_for_session')
              .timeout(const Duration(seconds: 8));
          if (res is Map && res['id'] != null) {
            found = Map<String, dynamic>.from(res);
          }
        } catch (e) {
          debugPrint('detect_courier_for_session: $e');
        }
      }

      if (found == null) {
        final phone = _normalizeYemenDigits(
            (appState.userProfile?['phone'] ?? '').toString());
        if (phone.length >= 9) {
          try {
            final res = await client
                .rpc('detect_staff_by_phone', params: {'p_phone': phone})
                .timeout(const Duration(seconds: 8));
            if (res is Map) {
              final dynamic nested = res['courier'];
              if (nested is Map && nested['id'] != null) {
                found = Map<String, dynamic>.from(nested);
              } else if ((res['role'] ?? '').toString() == 'courier' &&
                  res['id'] != null) {
                found = Map<String, dynamic>.from(res);
              }
            }
          } catch (e) {
            debugPrint('detect_staff_by_phone(courier): $e');
          }
        }
      }

      final bool nowCourier = found != null;
      if (mounted &&
          (nowCourier != _staffIsCourier || found != _courierExtraRecord)) {
        setState(() {
          _staffIsCourier = nowCourier;
          _courierExtraRecord = found;
        });
      }
    } finally {
      _courierProbeInFlight = false;
    }
  }

  void _scheduleCourierProbe(AppState appState) {
    if (_staffIsCourier || _courierProbeInFlight) return;
    final last = _lastCourierProbeAt;
    if (last != null &&
        DateTime.now().difference(last) < const Duration(seconds: 30)) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_probeCourierCapability(appState));
    });
  }

  Future<void> _openCourierPanel(
      BuildContext context, AppState appState) async {
    final record = _courierExtraRecord ?? _detectedCourierRecord;
    if (record != null && appState.currentCourier == null) {
      appState.currentCourier = record;
    }
    if (!context.mounted) return;
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const CourierScreen()),
    );
  }

  Future<void> _openDetectedStaffPanel(
      BuildContext context, AppState appState) async {
    // الزر يظهر فقط بعد تعرّف الخادم على الرقم (الدالة detect_staff_by_phone).
    // أمان: لم نعد نفعّل isAdminLoggedIn يدوياً؛ شاشة المشرف تتحقق بنفسها
    // (جلسة بدور admin أو رقم موجود في جدول المشرفين) وتطرد غير المصرّح له.
    // وحماية البيانات الفعلية تتم في الخادم عبر RLS وليس في الواجهة.
    if (_detectedStaffRole == 'admin') {
      if (!context.mounted) return;
      Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const AdminScreen()),
      );
      return;
    }

    if (_detectedStaffRole == 'courier') {
      if (_detectedCourierRecord != null && appState.currentCourier == null) {
        appState.currentCourier = _detectedCourierRecord;
      }
      if (!context.mounted) return;
      Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const CourierScreen()),
      );
    }
  }

  bool _isWasalliRouteText(String value) {
    final trimmed = value.trim();
    return trimmed.contains('⬅️') ||
        trimmed.contains('➡️') ||
        trimmed.contains('من:') ||
        trimmed.contains('إلى:') ||
        trimmed.contains('وصل لي');
  }

  LatLng? _parseLatLngFromText(String? text) {
    if (text == null || text.trim().isEmpty) return null;
    final match = RegExp(
      r'([+-]?\d+(?:\.\d+)?)\s*[,،]\s*([+-]?\d+(?:\.\d+)?)',
    ).firstMatch(text);
    if (match == null) return null;
    final a = double.tryParse(match.group(1) ?? '');
    final b = double.tryParse(match.group(2) ?? '');
    if (a == null || b == null || !a.isFinite || !b.isFinite) return null;
    if (a >= 41.0 && a <= 56.0 && b >= 11.0 && b <= 20.0) {
      return LatLng(b, a);
    }
    if (a.abs() <= 90 && b.abs() <= 180) {
      return LatLng(a, b);
    }
    return null;
  }

  LatLng? _extractSavedCustomerLatLng(AppState appState) {
    final profile = appState.userProfile;
    if (profile != null) {
      final double? lat = double.tryParse(
          (profile['latitude'] ?? profile['lat'] ?? '').toString());
      final double? lng = double.tryParse(
          (profile['longitude'] ?? profile['lng'] ?? profile['lon'] ?? '')
              .toString());
      if (lat != null &&
          lng != null &&
          lat.isFinite &&
          lng.isFinite &&
          lat.abs() <= 90 &&
          lng.abs() <= 180 &&
          (lat != 0.0 || lng != 0.0)) {
        return LatLng(lat, lng);
      }

      final fromProfileAddr =
          _parseLatLngFromText((profile['address'] ?? '').toString());
      if (fromProfileAddr != null) return fromProfileAddr;
    }

    try {
      final dynamic savedList = (appState as dynamic).savedAddresses;
      if (savedList is List && savedList.isNotEmpty) {
        final preferred = savedList.firstWhere(
          (a) => a is Map && (a['is_default'] == true || a['isDefault'] == true),
          orElse: () => savedList.first,
        );
        if (preferred is Map) {
          final double? lat = double.tryParse(
              (preferred['latitude'] ?? preferred['lat'] ?? '').toString());
          final double? lng = double.tryParse(
              (preferred['longitude'] ?? preferred['lng'] ?? '').toString());
          if (lat != null && lng != null && (lat != 0.0 || lng != 0.0)) {
            return LatLng(lat, lng);
          }
          final addrText = (preferred['address'] ??
                  preferred['details'] ??
                  preferred['title'] ??
                  '')
              .toString();
          final parsed = _parseLatLngFromText(addrText);
          if (parsed != null) return parsed;
        }
      }
    } catch (_) {}

    return _parseLatLngFromText(_addressDescriptionController.text);
  }

  String _extractSavedCustomerAddressText(AppState appState) {
    final profile = appState.userProfile;
    if (profile != null) {
      final rawAddr = (profile['address'] ?? '').toString().trim();
      if (rawAddr.isNotEmpty && !_isWasalliRouteText(rawAddr)) {
        return rawAddr;
      }
    }
    try {
      final dynamic savedList = (appState as dynamic).savedAddresses;
      if (savedList is List && savedList.isNotEmpty) {
        final preferred = savedList.firstWhere(
          (a) => a is Map && (a['is_default'] == true || a['isDefault'] == true),
          orElse: () => savedList.first,
        );
        if (preferred is Map) {
          final addrText = (preferred['address'] ??
                  preferred['details'] ??
                  preferred['title'] ??
                  '')
              .toString()
              .trim();
          if (addrText.isNotEmpty && !_isWasalliRouteText(addrText)) {
            return addrText;
          }
        }
      }
    } catch (_) {}
    return '';
  }

  void _syncLockedProfileControllers(AppState appState,
      {bool forceRefreshAddress = false}) {
    final profile = appState.userProfile;
    final sig = profile == null
        ? ''
        : '${profile['id']}|${profile['name']}|${profile['phone']}|${profile['address']}|${profile['latitude']}|${profile['longitude']}';
    if (!forceRefreshAddress && sig == _lastSyncedProfileSignature) return;
    _lastSyncedProfileSignature = sig;

    if (profile != null) {
      final newName = (profile['name'] ?? '').toString().trim();
      final newPhone = (profile['phone'] ?? '').toString().trim();
      if (_nameController.text != newName) _nameController.text = newName;
      if (_phoneController.text != newPhone) _phoneController.text = newPhone;
      unawaited(_checkStaffRoleForPhone(appState));
    } else {
      _lastCheckedStaffPhone = '';
      _detectedCourierRecord = null;
      _detectedStaffRole = null;
      _staffIsCourier = false;
      _courierExtraRecord = null;
    }

    final savedAddress = _extractSavedCustomerAddressText(appState);
    if ((forceRefreshAddress ||
            _addressDescriptionController.text.trim().isEmpty) &&
        savedAddress.isNotEmpty) {
      if (_addressDescriptionController.text != savedAddress) {
        _addressDescriptionController.text = savedAddress;
      }
    }

    final savedLatLng = _extractSavedCustomerLatLng(appState);
    if (savedLatLng != null) {
      _selectedDeliveryLatLng = savedLatLng;
    }
  }

  Future<void> _saveAndApplyCustomerAddress({
    required AppState appState,
    required String addressText,
    required LatLng? latLng,
    String title = 'عنوان محفوظ',
  }) async {
    final cleanAddr = addressText.trim();
    if (cleanAddr.isEmpty) return;

    final coordsSuffix = latLng != null
        ? ' (${latLng.latitude.toStringAsFixed(6)}, ${latLng.longitude.toStringAsFixed(6)})'
        : '';
    final fullAddress = (latLng != null &&
            !cleanAddr.contains(latLng.latitude.toStringAsFixed(4)))
        ? '$cleanAddr$coordsSuffix'
        : cleanAddr;

    _addressDescriptionController.text = fullAddress;
    if (latLng != null) {
      _selectedDeliveryLatLng = latLng;
    }

    if (appState.userProfile != null) {
      appState.userProfile!['address'] = fullAddress;
      if (latLng != null) {
        appState.userProfile!['latitude'] = latLng.latitude;
        appState.userProfile!['longitude'] = latLng.longitude;
      }
      final userId = appState.userProfile!['id'];
      if (userId != null) {
        try {
          await Supabase.instance.client.from('customers').update({
            'address': fullAddress,
            if (latLng != null) 'latitude': latLng.latitude,
            if (latLng != null) 'longitude': latLng.longitude,
          }).eq('id', userId);
        } catch (e) {
          debugPrint('⚠️ تعذر تحديث عنوان العميل في قاعدة البيانات: $e');
        }
      }
    }

    try {
      final dynamic dyn = appState;
      final res = dyn.addSavedAddress(
        title: title,
        address: fullAddress,
        latitude: latLng?.latitude,
        longitude: latLng?.longitude,
        isDefault: true,
      );
      if (res is Future) await res;
    } catch (_) {}

    _lastSyncedProfileSignature = '';
    if (mounted) setState(() {});
  }

  Future<void> _openAddNewAddressFlow(
      BuildContext context, AppState appState) async {
    final existingPoint =
        _selectedDeliveryLatLng ?? _extractSavedCustomerLatLng(appState);
    final existingAddr = _addressDescriptionController.text.trim().isNotEmpty
        ? _addressDescriptionController.text.trim()
        : _extractSavedCustomerAddressText(appState);

    final result = await Navigator.push(
      context,
      PageRouteBuilder(
        pageBuilder: (context, animation, secondaryAnimation) =>
            MapLocationScreen(
          initialPoint: existingPoint,
          customerLocation: existingPoint,
          initialAddress: existingAddr.isNotEmpty ? existingAddr : null,
          showCourierLive: false,
        ),
        transitionsBuilder: (context, animation, secondaryAnimation, child) {
          return FadeTransition(opacity: animation, child: child);
        },
      ),
    );

    if (result != null && result is Map) {
      final newAddr = (result['address'] ?? '').toString().trim();
      final LatLng? newLatLng = result['latLng'] is LatLng
          ? result['latLng'] as LatLng
          : _parseLatLngFromText(newAddr);

      if (newAddr.isNotEmpty || newLatLng != null) {
        final resolvedText = newAddr.isNotEmpty
            ? newAddr
            : 'موقع محدد على الخريطة (${newLatLng!.latitude.toStringAsFixed(6)}, ${newLatLng.longitude.toStringAsFixed(6)})';

        // لا يُحفظ العنوان إلا بعد تأكيد رقم الهاتف برمز OTP.
        if (!context.mounted) return;
        final ownerPhone = (appState.userProfile?['phone'] ?? '').toString();
        final otpOk = await confirmPhoneWithOtp(
          context,
          appState,
          ownerPhone,
          title: 'تأكيد حفظ العنوان 🔐',
          message:
              'لحماية حسابك، تم إرسال رمز التحقق إلى الرقم $ownerPhone. أدخله لتأكيد حفظ العنوان.',
          confirmLabel: 'تحقق وحفظ',
        );
        if (!otpOk) {
          if (context.mounted) {
            _showCleanSnackBar(
                context, 'لم يتم حفظ العنوان لأن رقم الهاتف لم يتم تأكيده.');
          }
          return;
        }

        await _saveAndApplyCustomerAddress(
          appState: appState,
          addressText: resolvedText,
          latLng: newLatLng,
          title: 'عنوان مضاف من الخريطة',
        );
        if (context.mounted) {
          _showCleanSnackBar(
              context, 'تم حفظ العنوان الجديد وتعيينه كعنوان افتراضي بنجاح');
        }
      }
    }
  }

  bool _isWithinWorkingHours(int nowHour, int startHour, int endHour) {
    final start = ((startHour % 24) + 24) % 24;
    final end = ((endHour % 24) + 24) % 24;
    if (start == end) return true;
    if (start < end) {
      return nowHour >= start && nowHour < end;
    } else {
      return nowHour >= start || nowHour < end;
    }
  }

  bool _isStoreOpenStatus(Map<String, dynamic> store, AppState appState) {
    if (store.containsKey('is_open') && store['is_open'] != null) {
      final v = store['is_open'];
      if (v is bool) return v;
      final str = v.toString().trim().toLowerCase();
      if (str == 'false' || str == '0' || str == 'closed') return false;
      if (str == 'true' || str == '1' || str == 'open') return true;
    }
    if (store.containsKey('status') && store['status'] != null) {
      final st = store['status'].toString().trim().toLowerCase();
      if (st == 'closed' || st == 'مغلق') return false;
      if (st == 'open' || st == 'مفتوح') return true;
    }
    return _isEffectiveStoreOpen(appState);
  }

  bool _isEffectiveStoreOpen(AppState appState) {
    if (!appState.isStoreOpen) return false;
    final int nowHour = DateTime.now().hour;
    return _isWithinWorkingHours(nowHour, appState.startHour, appState.endHour);
  }

  bool _isStoreClosedNow(AppState appState) {
    if (!_isEffectiveStoreOpen(appState)) return true;

    for (final item in appState.cartItems) {
      final storeName = item.restaurantId.trim().toLowerCase();
      if (storeName.isEmpty) continue;
      for (final store in appState.restaurantsList) {
        if ((store['name'] ?? '').toString().trim().toLowerCase() ==
            storeName) {
          if (!_isStoreOpenStatus(store, appState)) {
            return true;
          }
        }
      }
    }

    return false;
  }

  Future<void> _showStoreClosedAlertDialog(
      BuildContext context, AppState appState, Color cardBg, Color textColor) {
    final accent = _accent(appState);
    final String hoursText =
        '${_formatHourLabel(appState.startHour)} - ${_formatHourLabel(appState.endHour)}';

    return showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          backgroundColor: cardBg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: const BorderSide(color: Colors.redAccent, width: 1.4),
          ),
          title: const Row(
            children: [
              Icon(Icons.store_mall_directory_outlined,
                  color: Colors.redAccent, size: 28),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  'المتجر مغلق حالياً',
                  style: TextStyle(
                    color: Colors.redAccent,
                    fontWeight: FontWeight.bold,
                    fontSize: 16.5,
                  ),
                ),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'عذراً، لا يمكن إتمام وتأكيد الطلب في الوقت الحالي لأن المتجر مغلق أو خارج ساعات العمل الرسمية.',
                style: TextStyle(
                  color: textColor,
                  fontSize: 13.5,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: Colors.redAccent.withOpacity(0.1),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.redAccent.withOpacity(0.35)),
                ),
                child: Row(
                  children: [
                    Icon(Icons.access_time_filled_rounded,
                        color: accent, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'ساعات العمل: $hoursText',
                        style: TextStyle(
                          color: textColor,
                          fontWeight: FontWeight.bold,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          actions: [
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.redAccent,
                  foregroundColor: Colors.white,
                  minimumSize: const Size(double.infinity, 46),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12)),
                ),
                onPressed: () {
                  Navigator.of(dialogCtx).pop();
                },
                child: const Text(
                  'حسناً، فهمت',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14.5),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _showCleanSnackBar(
    BuildContext context,
    String message, {
    Duration duration = const Duration(seconds: 2),
    Color? backgroundColor,
    SnackBarAction? action,
  }) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).clearSnackBars();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        duration: duration,
        backgroundColor: backgroundColor,
        action: action,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    );
  }

  String _formatPrice(double value) {
    if (value % 1 == 0) {
      return value.toInt().toString();
    }
    return value.toStringAsFixed(1);
  }

  String _formatHourLabel(int hour) {
    final normalized = ((hour % 24) + 24) % 24;
    if (normalized == 0 || normalized == 24) return '12:00 ص';
    if (normalized == 12) return '12:00 م';
    if (normalized < 12) return '$normalized:00 ص';
    return '${normalized - 12}:00 م';
  }

  String formatLocationAddress(String? rawAddress, {bool forProfile = false}) {
    if (rawAddress == null || rawAddress.trim().isEmpty) {
      return 'تعز - مركز المدينة';
    }
    final trimmed = rawAddress.trim();
    if (forProfile && _isWasalliRouteText(trimmed)) {
      return 'تعز - مركز المدينة';
    }
    return trimmed;
  }

  /// استخراج اسم المطعم/المتجر المحدد لكل صنف أو طلب بدقة لتوضيحه للمندوب والمشرف والعميل
  String _inferStoreForItemName(AppState appState, String itemName) {
    final lowerName = itemName.toLowerCase();
    for (final c in appState.cartItems) {
      if (c.restaurantId.trim().isNotEmpty &&
          (lowerName.contains(c.name.toLowerCase()) ||
              c.name.toLowerCase().contains(lowerName))) {
        return c.restaurantId.trim();
      }
    }
    for (final p in appState.products) {
      if (p.restaurantName.trim().isNotEmpty &&
          p.name.trim().isNotEmpty &&
          (lowerName.contains(p.name.trim().toLowerCase()) ||
              p.name.trim().toLowerCase().contains(lowerName))) {
        return p.restaurantName.trim();
      }
    }
    return '';
  }

  /// استخراج وتنظيف تفاصيل المنتجات وإظهار المطعم/القسم بجانب كل صنف لتفادي التباس تعدد المطاعم
  Map<String, dynamic> extractStructuredOrderItems(
      Map<dynamic, dynamic> order) {
    final appState = _observedAppState;
    final String fallbackStore = (order['restaurant_name'] ??
            order['restaurantName'] ??
            order['store_name'] ??
            order['merchant_name'] ??
            '')
        .toString()
        .trim();

    final List<String> cleanLines = [];
    int totalItemsCount = 0;

    final rawCandidates = [
      order['items_json'],
      order['order_items'],
      order['items'],
      order['items_desc'],
      order['items_description'],
      order['details'],
    ];

    dynamic chosenCandidate;
    for (final candidate in rawCandidates) {
      if (candidate == null) continue;
      if (candidate is List && candidate.isNotEmpty) {
        chosenCandidate = candidate;
        break;
      }
      final str = candidate.toString().trim();
      if (str.isNotEmpty && str.toLowerCase() != 'null') {
        if (str.startsWith('[')) {
          try {
            final decoded = jsonDecode(str);
            if (decoded is List && decoded.isNotEmpty) {
              chosenCandidate = decoded;
              break;
            }
          } catch (_) {}
        }
        chosenCandidate = str;
        break;
      }
    }

    if (chosenCandidate is List) {
      for (final entry in chosenCandidate) {
        if (entry is Map) {
          final name =
              (entry['name'] ?? entry['title'] ?? entry['item_name'] ?? '')
                  .toString()
                  .trim();
          final qty = int.tryParse(
                  (entry['quantity'] ?? entry['qty'] ?? entry['count'] ?? 1)
                      .toString()) ??
              1;
          final price = _parseDoubleSafe(
              entry['total_price'] ?? entry['line_total'] ?? entry['price'],
              fallback: 0.0);
          final note =
              (entry['notes'] ?? entry['details'] ?? '').toString().trim();
          final itemStore = (entry['restaurant_name'] ??
                  entry['store_name'] ??
                  (appState != null
                      ? _inferStoreForItemName(appState, name)
                      : '') ??
                  fallbackStore)
              .toString()
              .trim();

          if (name.isEmpty) continue;
          totalItemsCount += qty;
          final storeTag = (itemStore.isNotEmpty && itemStore != 'المطعم')
              ? ' [$itemStore]'
              : '';
          final priceStr = price > 0 ? ' (${_formatPrice(price)} ر.ي)' : '';
          final noteStr = note.isNotEmpty ? ' — $note' : '';
          cleanLines.add('• $name$storeTag × $qty$priceStr$noteStr');
        } else {
          final text = entry.toString().trim();
          if (text.isNotEmpty) {
            final qMatch = RegExp(r'(?:x|×)\s*(\d+)', caseSensitive: false)
                .firstMatch(text);
            totalItemsCount +=
                qMatch != null ? (int.tryParse(qMatch.group(1)!) ?? 1) : 1;
            cleanLines.add('• $text');
          }
        }
      }
    } else if (chosenCandidate is String) {
      String raw = OrderTextUtils.normalizeItemsDescription(chosenCandidate);

      if (raw.contains(' — ')) {
        final parts = raw.split(' — ');
        if (parts.length == 2 &&
            parts[0].contains('ر.ي') &&
            !parts[1].contains('ر.ي') &&
            parts[1].contains('x')) {
          raw = parts[0].trim();
        }
      }

      String headerStore = '';
      final headerMatch =
          RegExp(r'^\[(?:المطعم|المتجر|الطلب من)\s*:\s*([^\]]+)\]\s*')
              .firstMatch(raw);
      if (headerMatch != null) {
        headerStore = (headerMatch.group(1) ?? '').trim();
        raw = raw.replaceFirst(headerMatch.group(0)!, '').trim();
      }

      // الأصناف التي فيها "الوصف:" (طلبات السعر المتغير) تبقى سطراً واحداً كاملاً
      // حتى لا تتمزق تفاصيل العميل عند الفواصل داخلها.
      final segments = raw
          .split(RegExp(r'\s*/\s*|\n+'))
          .expand((piece) => piece.contains('الوصف')
              ? <String>[piece]
              : piece.split(RegExp(
                  r'\s*,\s*(?=(?:[^()]*\([^()]*\))*[^()]*$)')))
          .map((s) => s.replaceFirst(RegExp(r'^[•\-\*]\s*'), '').trim())
          .where((s) => s.isNotEmpty)
          .toList();

      final Set<String> seenNormalized = {};
      for (final seg in segments) {
        final normKey = seg.replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
        if (seenNormalized.contains(normKey)) continue;
        seenNormalized.add(normKey);

        final qtyMatch = RegExp(r'(?:\(?\s*(?:x|×|العدد\s*:)\s*(\d+)\s*\)?)',
                caseSensitive: false)
            .firstMatch(seg);
        final qty =
            qtyMatch != null ? (int.tryParse(qtyMatch.group(1)!) ?? 1) : 1;
        totalItemsCount += qty;

        String lineText = seg;
        final hasBracketStore = lineText.contains('[');
        if (!hasBracketStore) {
          final inferred = appState != null
              ? _inferStoreForItemName(appState, lineText)
              : '';
          final resolvedItemStore = inferred.isNotEmpty
              ? inferred
              : (headerStore.isNotEmpty && !headerStore.contains('+')
                  ? headerStore
                  : fallbackStore);
          if (resolvedItemStore.isNotEmpty &&
              resolvedItemStore != 'المطعم' &&
              !lineText.contains(resolvedItemStore)) {
            lineText = '$lineText — [$resolvedItemStore]';
          }
        }
        cleanLines.add('• $lineText');
      }
    }

    final formattedText = cleanLines.isNotEmpty
        ? cleanLines.join('\n')
        : 'لا توجد تفاصيل مسجلة للمنتجات';

    return {
      'lines': cleanLines,
      'formattedText': formattedText,
      'totalCount': totalItemsCount > 0 ? totalItemsCount : cleanLines.length,
    };
  }

  String extractOrderItemsDetails(Map<dynamic, dynamic> order) {
    return extractStructuredOrderItems(order)['formattedText'] as String;
  }

  double _parseDoubleSafe(dynamic val, {double fallback = 0.0}) {
    if (val == null) return fallback;
    if (val is num) return val.isFinite ? val.toDouble() : fallback;
    final cleaned = val.toString().replaceAll(RegExp(r'[^0-9.\-]'), '').trim();
    if (cleaned.isEmpty) return fallback;
    final parsed = double.tryParse(cleaned);
    return (parsed != null && parsed.isFinite) ? parsed : fallback;
  }

  Map<String, double> extractOrderFinancials(Map<dynamic, dynamic> order) {
    final double deliveryFee = _parseDoubleSafe(
        order['delivery_fee'] ?? order['deliveryFee'],
        fallback: 0.0);

    final dynamic rawExplicitProducts = order['products_total'] ??
        order['products_price'] ??
        order['items_price'] ??
        order['subtotal'];

    final double totalPriceField = _parseDoubleSafe(
        order['total_price'] ?? order['totalPrice'],
        fallback: 0.0);

    final double productsPrice = rawExplicitProducts != null &&
            rawExplicitProducts.toString().trim().isNotEmpty
        ? _parseDoubleSafe(rawExplicitProducts, fallback: 0.0)
        : ((deliveryFee > 0 && totalPriceField >= deliveryFee)
            ? (totalPriceField - deliveryFee)
            : totalPriceField);

    final double dbTotalAmount = _parseDoubleSafe(
      order['total_amount'] ?? order['total'] ?? order['grand_total'],
      fallback: 0.0,
    );

    final double grandTotal =
        dbTotalAmount > 0 ? dbTotalAmount : (productsPrice + deliveryFee);

    return {
      'productsPrice': productsPrice,
      'deliveryFee': deliveryFee,
      'grandTotal': grandTotal,
    };
  }

  bool _isPharmacyCategory(String? categoryName) {
    final c = (categoryName ?? '').trim().toLowerCase();
    return c == 'الصيدلية الآمنة' || c == 'الصيدلية' || c == 'الصيدليات';
  }

  bool _isGiftCategory(String? categoryName) {
    final c = (categoryName ?? '').trim().toLowerCase();
    return c == 'هدايا واكسسوارات' || c == 'هدايا' || c == 'الهدايا';
  }

  bool _isHomeProjectCategory(String? categoryName) {
    final c = (categoryName ?? '').trim().toLowerCase();
    return c == 'مشاريع منزلية' ||
        c == 'المشاريع المنزلية' ||
        c == 'home_projects';
  }

  bool _isProduceCategory(String? categoryName) {
    final c = (categoryName ?? '').trim().toLowerCase();
    return c == 'الخضار والفواكه' ||
        c == 'خضار وفواكه' ||
        c == 'خضروات' ||
        c == 'خضار' ||
        c == 'فواكه';
  }

  bool _isGroceryCategory(String? categoryName) {
    final c = (categoryName ?? '').trim().toLowerCase();
    return c == 'البقالات' ||
        c == 'بقالة' ||
        c == 'بقالات' ||
        c == 'سوبرماركت' ||
        c == 'تموينات';
  }

  bool _supportsLaterPricedFreeForm(String? categoryName) {
    return _isGroceryCategory(categoryName) ||
        _isPharmacyCategory(categoryName) ||
        _isGiftCategory(categoryName) ||
        _isProduceCategory(categoryName);
  }

  bool _isLaterPricedProduct(ProductModel product) {
    return product.isVariablePrice;
  }

  bool _isManualPriceProduct(ProductModel product) {
    return false;
  }

  void _addMultiItemRow() {
    setState(() {
      _multiItemEntries.add(_MultiItemDraftEntry());
    });
  }

  void _removeMultiItemRow(int index) {
    if (_multiItemEntries.length <= 1) return;
    setState(() {
      final removed = _multiItemEntries.removeAt(index);
      removed.dispose();
    });
  }

  void _resetMultiItemRows() {
    for (int i = _multiItemEntries.length - 1; i >= 1; i--) {
      _multiItemEntries.removeAt(i).dispose();
    }
    _multiItemEntries.first.nameController.clear();
    _multiItemEntries.first.detailsController.clear();
  }

  Future<List<dynamic>> _fetchActivePromoBanners() async {
    try {
      final res = await Supabase.instance.client
          .from('promo_banners')
          .select()
          .eq('is_active', true)
          .order('id', ascending: false);
      return res;
    } catch (e) {
      debugPrint('⚠️ تعذر جلب البانرات الإعلانية: $e');
      return const [];
    }
  }

  Future<void> _fetchCustomerRatingsSummaries() async {
    if (_isLoadingRatings) return;
    _isLoadingRatings = true;
    try {
      final rows = await Supabase.instance.client
          .from('ratings_and_reviews')
          .select('target_type, target_id, rating');
      final Map<String, List<double>> restaurantScores = {};
      final Map<String, List<double>> productScores = {};
      for (final row in rows) {
        if (row is! Map) continue;
        final type = (row['target_type'] ?? '').toString().trim().toLowerCase();
        final targetId = (row['target_id'] ?? '').toString().trim();
        final ratingVal = double.tryParse(row['rating']?.toString() ?? '');
        if (targetId.isEmpty || ratingVal == null || ratingVal <= 0) continue;
        if (type == 'restaurant' || type == 'restaurants' || type == 'store') {
          restaurantScores
              .putIfAbsent(targetId.toLowerCase(), () => [])
              .add(ratingVal);
        } else if (type == 'product' || type == 'products' || type == 'item') {
          productScores
              .putIfAbsent(targetId.toLowerCase(), () => [])
              .add(ratingVal);
        }
      }
      final Map<String, double> rAvg = {};
      final Map<String, int> rCnt = {};
      restaurantScores.forEach((key, list) {
        if (list.isNotEmpty) {
          final sum = list.fold<double>(0, (a, b) => a + b);
          rAvg[key] = sum / list.length;
          rCnt[key] = list.length;
        }
      });
      final Map<String, double> pAvg = {};
      final Map<String, int> pCnt = {};
      productScores.forEach((key, list) {
        if (list.isNotEmpty) {
          final sum = list.fold<double>(0, (a, b) => a + b);
          pAvg[key] = sum / list.length;
          pCnt[key] = list.length;
        }
      });
      if (!mounted) return;
      setState(() {
        _restaurantAvgRatings
          ..clear()
          ..addAll(rAvg);
        _restaurantRatingCounts
          ..clear()
          ..addAll(rCnt);
        _productAvgRatings
          ..clear()
          ..addAll(pAvg);
        _productRatingCounts
          ..clear()
          ..addAll(pCnt);
      });
    } catch (e) {
      debugPrint('⚠️ تعذر جلب ملخص تقييمات العميل: $e');
    } finally {
      _isLoadingRatings = false;
    }
  }

  void _onSearchTextChanged(String val) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 240), () {
      if (!mounted) return;
      final normalized = val.trim().toLowerCase();
      if (normalized != _debouncedSearchQuery) {
        setState(() {
          _debouncedSearchQuery = normalized;
        });
      }
    });
  }

  void _clearSearchState() {
    _searchDebounce?.cancel();
    _searchController.clear();
    _debouncedSearchQuery = '';
  }

  String _searchHintText() {
    switch (_searchScope) {
      case 'products':
        return 'ابحث في أسماء المنتجات والوجبات...';
      case 'stores':
        return 'ابحث عن متجر، مطعم، أو مشروع منزلي...';
      case 'subCategories':
        return 'ابحث عن قسم داخلي (مثل: الوافل، الكريب)...';
      default:
        return 'ابحث عن منتج، متجر، أو قسم داخلي...';
    }
  }

  bool _matchesProductSearch(ProductModel product, String query) {
    if (query.isEmpty) return true;
    switch (_searchScope) {
      case 'products':
        return product.name.toLowerCase().contains(query);
      case 'stores':
        return product.restaurantName.toLowerCase().contains(query);
      case 'subCategories':
        return product.subCategory.toLowerCase().contains(query);
      default:
        return product.name.toLowerCase().contains(query) ||
            product.restaurantName.toLowerCase().contains(query) ||
            product.subCategory.toLowerCase().contains(query) ||
            product.category.toLowerCase().contains(query);
    }
  }

  List<Map<String, String>> _findMatchingStores(
      AppState appState, String query) {
    if (query.isEmpty) return const [];
    final Map<String, Map<String, String>> uniqueStores = {};
    for (final r in appState.restaurantsList) {
      final name = (r['name'] ?? '').toString().trim();
      final cat = (r['category'] ?? r['type'] ?? '').toString().trim();
      if (name.isEmpty) continue;
      if (name.toLowerCase().contains(query) ||
          cat.toLowerCase().contains(query)) {
        uniqueStores.putIfAbsent(
          name.toLowerCase(),
          () => {'name': name, 'category': cat.isNotEmpty ? cat : 'المطاعم'},
        );
      }
    }
    for (final hp in appState.homeProjectsList) {
      final name = (hp['name'] ?? '').toString().trim();
      if (name.isEmpty) continue;
      if (name.toLowerCase().contains(query)) {
        uniqueStores.putIfAbsent(
          name.toLowerCase(),
          () => {'name': name, 'category': 'مشاريع منزلية'},
        );
      }
    }
    for (final p in appState.products) {
      final name = p.restaurantName.trim();
      if (name.isEmpty) continue;
      if (name.toLowerCase().contains(query)) {
        uniqueStores.putIfAbsent(
          name.toLowerCase(),
          () => {
            'name': name,
            'category': p.category.trim().isNotEmpty
                ? p.category.trim()
                : 'المطاعم',
          },
        );
      }
    }
    for (final giftStore in _defaultGiftStores) {
      if (giftStore.toLowerCase().contains(query)) {
        uniqueStores.putIfAbsent(
          giftStore.toLowerCase(),
          () => {'name': giftStore, 'category': 'هدايا واكسسوارات'},
        );
      }
    }
    return uniqueStores.values.take(6).toList();
  }

  String _resolveStoreCategory(AppState appState, String storeName) {
    final lower = storeName.trim().toLowerCase();
    for (final r in appState.restaurantsList) {
      if ((r['name'] ?? '').toString().trim().toLowerCase() == lower) {
        final cat = (r['category'] ?? r['type'] ?? '').toString().trim();
        if (cat.isNotEmpty) return cat;
      }
    }
    for (final hp in appState.homeProjectsList) {
      if ((hp['name'] ?? '').toString().trim().toLowerCase() == lower) {
        return 'مشاريع منزلية';
      }
    }
    for (final p in appState.products) {
      if (p.restaurantName.trim().toLowerCase() == lower &&
          p.category.trim().isNotEmpty) {
        return p.category.trim();
      }
    }
    if (_defaultGiftStores.any((s) => s.toLowerCase() == lower)) {
      return 'هدايا واكسسوارات';
    }
    return 'المطاعم';
  }

  double? _resolveStoreRating(AppState appState, String storeName,
      {Map<String, dynamic>? storeMap}) {
    final lower = storeName.trim().toLowerCase();
    if (_restaurantAvgRatings.containsKey(lower)) {
      return _restaurantAvgRatings[lower];
    }
    final fromState = appState.getRestaurantRatingInfo(
      restaurantId: storeMap?['id']?.toString(),
      restaurantName: storeName,
    );
    if (fromState != null && fromState['avg'] != null) {
      final parsed = double.tryParse(fromState['avg'].toString());
      if (parsed != null && parsed > 0) return parsed;
    }
    final direct = storeMap?['rating'] ??
        storeMap?['avg_rating'] ??
        storeMap?['average_rating'];
    if (direct != null) {
      final parsed = double.tryParse(direct.toString());
      if (parsed != null && parsed > 0) return parsed;
    }
    for (final r in appState.restaurantsList) {
      if ((r['name'] ?? '').toString().trim().toLowerCase() == lower) {
        final rVal = r['rating'] ?? r['avg_rating'] ?? r['average_rating'];
        if (rVal != null) {
          final parsed = double.tryParse(rVal.toString());
          if (parsed != null && parsed > 0) return parsed;
        }
      }
    }
    return null;
  }

  void _onAppStateChanged() {
    if (!mounted || _observedAppState == null) return;
    final appState = _observedAppState!;

    _syncLockedProfileControllers(appState);

    final currentUnread = appState.unreadNotificationsCount;
    if (currentUnread > _previousUnreadCount) {
      _latestNotificationText =
          appState.latestNotificationMessage ?? 'إشعار جديد!';
      _popupAnimController.forward(from: 0.0);
      setState(() => _showPopupBadge = true);
      _popupHideTimer?.cancel();
      _popupHideTimer = Timer(const Duration(seconds: 4), () {
        if (!mounted) return;
        _popupAnimController.reverse().then((_) {
          if (mounted) setState(() => _showPopupBadge = false);
        });
      });
      _previousUnreadCount = currentUnread;
    } else if (currentUnread < _previousUnreadCount) {
      _previousUnreadCount = currentUnread;
    }

    _schedulePostFrameDialogsCheck(appState);
  }

  void _schedulePostFrameDialogsCheck(AppState appState) {
    if (_postFrameSyncScheduled) return;
    _postFrameSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _postFrameSyncScheduled = false;
      if (!mounted) return;
      final cardBg = appState.isDarkMode ? const Color(0xFF1E1E1E) : Colors.white;
      final textColor = appState.isDarkMode ? Colors.white : Colors.black87;
      _checkAndShowPricingDialog(context, appState, cardBg, textColor);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final appState = Provider.of<AppState>(context, listen: false);
    if (_observedAppState != appState) {
      _observedAppState?.removeListener(_onAppStateChanged);
      _observedAppState = appState;
      _observedAppState?.addListener(_onAppStateChanged);
      _previousUnreadCount = appState.unreadNotificationsCount;
      _schedulePostFrameDialogsCheck(appState);
    }
  }

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialTabIndex.clamp(0, 3);
    _promoPageController = PageController(viewportFraction: 0.92);
    _promoBannersFuture = _fetchActivePromoBanners();
    _shopScrollController.addListener(_onShopScroll);

    _popupAnimController = AnimationController(
      duration: const Duration(milliseconds: 400),
      vsync: this,
    );
    _popupScaleAnimation = CurvedAnimation(
      parent: _popupAnimController,
      curve: Curves.elasticOut,
    );

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final appState = Provider.of<AppState>(context, listen: false);
      unawaited(_initializeInitialData(appState));
      unawaited(FcmPushService.initialize());
      unawaited(appState.syncFcmTokenForCurrentUsers());

      _syncLockedProfileControllers(appState);
      _previousUnreadCount = appState.unreadNotificationsCount;
      _checkAndShowPrivacyPolicyDialog(context, appState);
    });
  }

  @override
  void dispose() {
    _observedAppState?.removeListener(_onAppStateChanged);
    _searchDebounce?.cancel();
    _popupHideTimer?.cancel();
    _promoPageController.dispose();
    _shopScrollController.removeListener(_onShopScroll);
    _shopScrollController.dispose();
    _otherOrdersScrollController.dispose();
    _popupAnimController.dispose();
    _searchController.dispose();
    _searchFocusNode.dispose();
    _customItemNameController.dispose();
    _customItemPriceController.dispose();
    _customItemNotesController.dispose();
    for (final entry in _multiItemEntries) {
      entry.dispose();
    }
    _nameController.dispose();
    _phoneController.dispose();
    _addressDescriptionController.dispose();
    super.dispose();
  }

  Future<void> _initializeInitialData(AppState appState) async {
    try {
      await Future.wait([
        appState.fetchStoreSettings(),
        appState.fetchRestaurantsAndCategories(),
        appState.fetchProductsFromSupabase(),
        _fetchCustomerRatingsSummaries(),
      ]);
    } catch (e) {
      debugPrint('⚠️ خطأ أثناء التحميل الأولي: $e');
    } finally {
      if (mounted) {
        setState(() => _isInitialFetching = false);
      }
    }
  }

  void scrollHomeToTop({bool animated = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      for (final controller in [
        _shopScrollController,
        _otherOrdersScrollController,
      ]) {
        if (controller.hasClients && controller.offset > 0) {
          if (animated) {
            controller.animateTo(
              0.0,
              duration: const Duration(milliseconds: 280),
              curve: Curves.easeOutCubic,
            );
          } else {
            controller.jumpTo(0.0);
          }
        }
      }
    });
  }

  void _resetToHomeView({bool clearSearch = true, bool animateScroll = true}) {
    FocusScope.of(context).unfocus();
    setState(() {
      _currentIndex = 0;
      selectedCategory = 'الكل';
      selectedRestaurantName = null;
      selectedStoreSubCategory = 'الكل';
      if (clearSearch) {
        _clearSearchState();
        _searchScope = 'all';
        _isSearching = false;
      }
    });
    scrollHomeToTop(animated: animateScroll);
  }

  void _onShopScroll() {
    if (!_shopScrollController.hasClients) return;
    final shouldShow = _shopScrollController.offset > 360;
    if (shouldShow != _showScrollToTop && mounted) {
      setState(() => _showScrollToTop = shouldShow);
    }
  }

  void _checkAndShowPrivacyPolicyDialog(BuildContext context, AppState appState) {
    final bool hasAcceptedPrivacy = appState.hasAcceptedPrivacyPolicy;
    final accent = _accent(appState);
    if (!hasAcceptedPrivacy && !_isPrivacyDialogOpen) {
      _isPrivacyDialogOpen = true;
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (dialogCtx) => Directionality(
          textDirection: TextDirection.rtl,
          child: AlertDialog(
            backgroundColor:
                appState.isDarkMode ? const Color(0xFF1E1E1E) : Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
              side: BorderSide(color: accent.withOpacity(0.5), width: 1.5),
            ),
            title: Row(
              children: [
                Icon(Icons.shield_outlined, color: accent, size: 26),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'شروط وسياسة تطبيق FAST',
                    style: TextStyle(
                        color: accent,
                        fontSize: 16,
                        fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
            content: SizedBox(
              width: double.maxFinite,
              height: 360,
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: appState.isDarkMode
                      ? const Color(0xFF121212)
                      : Colors.grey[100],
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: accent.withOpacity(0.3)),
                ),
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    const Text(
                      'مرحباً بك في تطبيق FAST لتوصيل الطلبات\nلضمان تقديم أفضل خدمة سريعة وآمنة، يرجى قراءة التعليمات والسياسات التالية بعناية:',
                      style: TextStyle(
                          color: Colors.grey, fontSize: 12, height: 1.4),
                    ),
                    const SizedBox(height: 12),
                    const Divider(color: Colors.white12),
                    const SizedBox(height: 8),
                    _buildPrivacyPoint(
                      '1. مراجعة وتأكيد تفاصيل الطلب:',
                      'يرجى قراءة تفاصيل (الطلب والعنوان) بعناية والتأكيد عليهما؛ حيث نعتذر عن قبول أي تغيير بعد اعتماد الطلب، ويتحمل العميل مسؤولية ذلك.',
                      accent,
                      appState.isDarkMode,
                    ),
                    const SizedBox(height: 12),
                    _buildPrivacyPoint(
                      '2. سياسة الحسابات والإيداع المالي:',
                      'لو الحساب إيداع، الإيداع يتم بعد استلام الطلب مباشرة مع إرسال البيان.',
                      accent,
                      appState.isDarkMode,
                    ),
                    const SizedBox(height: 12),
                    _buildPrivacyPoint(
                      '3. التواصل والاتصال بالمندوب:',
                      'لا تغلق تلفونك حتى تتم عملية التوصيل.',
                      accent,
                      appState.isDarkMode,
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: accent,
                    foregroundColor:
                        appState.isDarkMode ? Colors.black : Colors.white,
                    minimumSize: const Size(double.infinity, 48),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12)),
                  ),
                  onPressed: () {
                    appState.setPrivacyPolicyAccepted(true);
                    _isPrivacyDialogOpen = false;
                    Navigator.pop(dialogCtx);
                    unawaited(() async {
                      String? role;
                      dynamic rowId;
                      if (appState.isAdminLoggedIn) {
                        role = 'admin';
                        rowId = appState.userProfile?['id'];
                      } else if (appState.currentCourier != null) {
                        role = 'courier';
                        rowId = appState.currentCourier?['id'];
                      } else if (appState.userProfile != null) {
                        role = 'customer';
                        rowId = appState.userProfile?['id'];
                      }
                      await FcmPushService.requestPermissionAndSyncToken(
                        role: role,
                        rowId: rowId,
                      );
                      await appState.syncFcmTokenForCurrentUsers();
                    }());
                  },
                  child: const Text('أقر وأوافق، متابعة للتطبيق',
                      style:
                          TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                ),
              ),
            ],
          ),
        ),
      ).whenComplete(() {
        _isPrivacyDialogOpen = false;
      });
    }
  }

  Widget _buildPrivacyPoint(
      String title, String desc, Color accent, bool isDark) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title,
            style: TextStyle(
                color: accent, fontWeight: FontWeight.bold, fontSize: 13)),
        const SizedBox(height: 3),
        Text(desc,
            style: TextStyle(
                color: isDark ? Colors.white70 : Colors.black87,
                fontSize: 12,
                height: 1.4)),
      ],
    );
  }

  Future<void> _launchWhatsApp(
      {String message = 'مرحباً، أود الاستفسار عن خدمة التوصيل'}) async {
    final uri = Uri.parse(
        'https://wa.me/$_supportPhoneIntl?text=${Uri.encodeComponent(message)}');
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } else if (mounted) {
      final appState = Provider.of<AppState>(context, listen: false);
      await appState.openFastWhatsApp(message: message);
    }
  }

  Future<void> _launchPhoneCall() async {
    final Uri url = Uri.parse('tel:$_supportPhoneDisplay');
    if (await canLaunchUrl(url)) {
      await launchUrl(url);
    }
  }

  Future<void> _launchWhatsAppForAd() async {
    await _launchWhatsApp(
        message: 'مرحباً، أريد الاستفسار عن حجز مساحة إعلانية في تطبيق FAST.');
  }

  Map<String, dynamic> _extractNotificationPayload(
      Map<String, dynamic> notification) {
    final Map<String, dynamic> payload = {};
    final nested = notification['data'] ??
        notification['additionalData'] ??
        notification['payload'];
    if (nested is Map) {
      nested.forEach((k, v) {
        payload[k.toString()] = v;
      });
    }
    for (final key in [
      'type',
      'event_type',
      'screen',
      'route',
      'target',
      'order_id',
      'orderId',
      'related_id',
      'chat_id',
      'chatId',
      'room_id',
      'roomId',
      'user_role',
      'userRole',
      'target_chat',
      'targetChat',
      'sender_id',
      'senderId',
      'other_user_id',
      'otherUserId',
      'title',
      'message',
      'body',
    ]) {
      if (notification[key] != null && !payload.containsKey(key)) {
        payload[key] = notification[key];
      }
    }
    return payload;
  }

  void _navigateByRole(BuildContext context, String resolvedRole,
      {int customerTabIndex = 2, Widget? fallbackScreen}) {
    if (resolvedRole == 'admin') {
      Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const AdminScreen()),
      );
      return;
    }
    if (resolvedRole == 'courier') {
      Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const CourierScreen()),
      );
      return;
    }
    if (fallbackScreen != null) {
      Navigator.push(
        context,
        PageRouteBuilder(
          pageBuilder: (context, animation, secondaryAnimation) =>
              fallbackScreen,
          transitionsBuilder: (context, animation, secondaryAnimation, child) {
            return FadeTransition(opacity: animation, child: child);
          },
        ),
      );
    } else {
      setState(() => _currentIndex = customerTabIndex);
    }
  }

  void _handleNotificationTap(
      BuildContext context, Map<String, dynamic> notification) {
    final appState = Provider.of<AppState>(context, listen: false);
    final payload = _extractNotificationPayload(notification);
    final String title = (payload['title'] ?? '').toString().trim();
    final String body =
        (payload['body'] ?? payload['message'] ?? '').toString().trim();
    final String combinedText = '$title $body'.toLowerCase();

    final String notifType = (payload['type'] ??
            payload['event_type'] ??
            payload['screen'] ??
            payload['route'] ??
            payload['target'] ??
            '')
        .toString()
        .trim()
        .toLowerCase();

    final String? chatId = (payload['chat_id'] ??
            payload['chatId'] ??
            payload['room_id'] ??
            payload['roomId'])
        ?.toString()
        .trim();

    final String? orderId = (payload['order_id'] ??
            payload['orderId'] ??
            payload['related_id'] ??
            _extractOrderIdFromText('$title $body'))
        ?.toString()
        .trim();

    final String explicitRole = (payload['user_role'] ?? payload['userRole'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    final String resolvedRole = explicitRole.isNotEmpty
        ? explicitRole
        : (appState.isAdminLoggedIn
            ? 'admin'
            : (appState.currentCourier != null ? 'courier' : 'customer'));

    final bool isChatNotification = notifType.contains('chat') ||
        notifType.contains('message') ||
        (chatId != null && chatId.isNotEmpty) ||
        title.contains('رسالة جديدة') ||
        body.contains('رسالة جديدة');

    if (isChatNotification &&
        ((orderId != null && orderId.isNotEmpty) ||
            (chatId != null && chatId.isNotEmpty))) {
      final String targetChat = (payload['target_chat'] ??
              payload['targetChat'] ??
              (resolvedRole == 'courier'
                  ? 'admin_courier'
                  : 'unified_order_chat'))
          .toString()
          .trim();
      Navigator.push(
        context,
        PageRouteBuilder(
          pageBuilder: (context, animation, secondaryAnimation) => ChatScreen(
            orderId: (orderId != null && orderId.isNotEmpty) ? orderId : chatId!,
            userRole: resolvedRole,
            targetChat: targetChat.isNotEmpty ? targetChat : 'unified_order_chat',
          ),
          transitionsBuilder: (context, animation, secondaryAnimation, child) {
            return FadeTransition(opacity: animation, child: child);
          },
        ),
      );
      return;
    }

    final bool isPricingNotification = notifType.contains('pricing') ||
        notifType.contains('price') ||
        notifType.contains('quote') ||
        combinedText.contains('تسعير') ||
        combinedText.contains('سعر') ||
        combinedText.contains('رسوم التوصيل');

    final bool isTrackingNotification = notifType.contains('track') ||
        notifType.contains('on_the_way') ||
        notifType.contains('ontheway') ||
        notifType.contains('arrived') ||
        combinedText.contains('في الطريق') ||
        combinedText.contains('وصل المندوب') ||
        combinedText.contains('تتبع');

    if (isPricingNotification) {
      _navigateByRole(context, resolvedRole, customerTabIndex: 2);
      return;
    }

    if (orderId != null && orderId.isNotEmpty) {
      if (isTrackingNotification) {
        Navigator.push(
          context,
          PageRouteBuilder(
            pageBuilder: (context, animation, secondaryAnimation) =>
                OrderTrackingScreen(orderIdParam: orderId),
            transitionsBuilder:
                (context, animation, secondaryAnimation, child) {
              return FadeTransition(opacity: animation, child: child);
            },
          ),
        );
        return;
      }
      _navigateByRole(context, resolvedRole, customerTabIndex: 2);
    } else {
      _navigateByRole(
        context,
        resolvedRole,
        fallbackScreen: const NotificationsScreen(),
      );
    }
  }

  String? _extractOrderIdFromText(String text) {
    final RegExp regExp = RegExp(r'(?:طلب|#)\s*(\d+)');
    final match = regExp.firstMatch(text);
    if (match != null && match.groupCount >= 1) {
      return match.group(1);
    }
    return null;
  }

  void _checkAndShowPricingDialog(
      BuildContext context, AppState appState, Color cardBg, Color textColor) {
    if (_isPrivacyDialogOpen ||
        _isPricingDialogShowing ||
        !appState.hasAcceptedPrivacyPolicy ||
        appState.userProfile == null ||
        appState.isAdminLoggedIn ||
        appState.currentCourier != null) return;
    final accent = _accent(appState);
    final customerOrders = appState.customerOrders;
    final signature = customerOrders
        .map((o) => '${o['id']}:${o['status']}')
        .join('|');
    if (signature == _lastCheckedOrdersSignature) return;
    _lastCheckedOrdersSignature = signature;

    for (var order in customerOrders) {
      final orderId = order['id']?.toString() ?? '';
      final status = order['status']?.toString() ?? '';
      final bool isAdminInitialPricing = status == 'pricingSentToCustomer' ||
          status == 'pricing_sent_to_customer';
      final bool isFinalVariablePricing =
          status == 'finalPricingSentToCustomer' ||
              status == 'final_pricing_sent_to_customer';
      final dialogKey = '$orderId:$status';

      if ((isAdminInitialPricing || isFinalVariablePricing) &&
          !_shownPricingDialogs.contains(dialogKey)) {
        _shownPricingDialogs.add(dialogKey);
        _isPricingDialogShowing = true;
        final formattedOrderCode =
            formatUnifiedOrderCode(orderId, isAdmin: false);
        final financials = extractOrderFinancials(order);
        final double deliveryFee = financials['deliveryFee'] ?? 0.0;
        final double finalProductsPrice = financials['productsPrice'] ?? 0.0;
        final double grandTotal = financials['grandTotal'] ?? 0.0;

        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!context.mounted) {
            _isPricingDialogShowing = false;
            return;
          }
          showDialog(
            context: context,
            barrierDismissible: false,
            builder: (context) => Directionality(
              textDirection: TextDirection.rtl,
              child: AlertDialog(
                backgroundColor: cardBg,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16)),
                title: Row(
                  children: [
                    Icon(Icons.notifications_active, color: accent),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        isFinalVariablePricing
                            ? 'تأكيد السعر النهائي للطلب'
                            : 'تسعيرة جديدة من المشرف',
                        style: TextStyle(color: accent, fontSize: 16),
                      ),
                    ),
                  ],
                ),
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('طلب $formattedOrderCode',
                        style: TextStyle(
                            color: accent, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 8),
                    Text(
                      '• سعر المنتجات: (${finalProductsPrice.toStringAsFixed(0)} ر.ي)',
                      style: TextStyle(color: textColor, fontSize: 14),
                    ),
                    Text(
                      '• رسوم التوصيل: (${deliveryFee.toStringAsFixed(0)} ر.ي)',
                      style: TextStyle(color: textColor, fontSize: 14),
                    ),
                    Text(
                      '• الإجمالي الكلي: ${grandTotal.toStringAsFixed(0)} ر.ي',
                      style: TextStyle(
                          color: accent,
                          fontWeight: FontWeight.bold,
                          fontSize: 14),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      isFinalVariablePricing
                          ? 'تنبيه: قام المندوب بتسعير المنتجات المحددة لاحقاً. هل توافق على الإجمالي الكلي لمتابعة التوصيل؟'
                          : 'هل توافق على رسوم التوصيل وتأكيد الطلب ليرسل للمندوب؟',
                      style: TextStyle(color: textColor, fontSize: 13),
                    ),
                  ],
                ),
                actions: [
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.green,
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10)),
                    ),
                    onPressed: () async {
                      if (isFinalVariablePricing) {
                        await appState.customerApprovePricing(order['id']);
                      } else {
                        await appState.customerConfirmOrder(order['id']);
                      }
                      if (!context.mounted) return;
                      Navigator.pop(context);
                      setState(() => _currentIndex = 2);
                      _showCleanSnackBar(
                        context,
                        isFinalVariablePricing
                            ? 'تمت الموافقة على السعر النهائي، يمكنك الآن متابعة سير المندوب!'
                            : 'تم تأكيد الطلب وإرساله للمندوب بنجاح!',
                      );
                    },
                    child: Text(
                      isFinalVariablePricing
                          ? 'موافقة ومتابعة التوصيل'
                          : 'موافقة وتأكيد الطلب',
                      style: const TextStyle(
                          color: Colors.white, fontWeight: FontWeight.bold),
                    ),
                  ),
                  TextButton(
                    style:
                        TextButton.styleFrom(foregroundColor: Colors.redAccent),
                    onPressed: () async {
                      await appState.customerCancelOrder(order['id']);
                      if (!context.mounted) return;
                      Navigator.pop(context);
                      _showCleanSnackBar(context, 'تم رفض الطلب وإلغاؤه');
                    },
                    child: const Text('إلغاء الطلب',
                        style: TextStyle(fontWeight: FontWeight.bold)),
                  ),
                ],
              ),
            ),
          ).whenComplete(() {
            _isPricingDialogShowing = false;
          });
        });
        break;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = context.select<AppState, bool>((s) => s.isDarkMode);
    final accent = isDark ? Colors.amber : const Color(0xFF0D47A1);
    final themeBg = isDark ? const Color(0xFF121212) : const Color(0xFFF7F8FA);
    final cardBg = isDark ? const Color(0xFF1E1E1E) : Colors.white;
    final textColor = isDark ? Colors.white : Colors.black87;

    return GestureDetector(
      onTap: () => FocusScope.of(context).unfocus(),
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, result) {
          if (didPop) return;
          if (_currentIndex == 0 && selectedRestaurantName != null) {
            setState(() {
              selectedRestaurantName = null;
              selectedStoreSubCategory = 'الكل';
            });
            scrollHomeToTop(animated: true);
          } else if (_currentIndex == 0 && selectedCategory != 'الكل') {
            setState(() {
              selectedCategory = 'الكل';
              selectedRestaurantName = null;
              selectedStoreSubCategory = 'الكل';
            });
            scrollHomeToTop(animated: true);
          } else if (_currentIndex != 0) {
            _resetToHomeView(clearSearch: false, animateScroll: true);
          } else {
            final appState = Provider.of<AppState>(context, listen: false);
            showExitConfirmationDialog(context, appState, cardBg, textColor);
          }
        },
        child: Directionality(
          textDirection: TextDirection.rtl,
          child: Scaffold(
            backgroundColor: themeBg,
            appBar: _buildAppBar(context, cardBg, accent, isDark),
            body: Column(
              children: [
                const _NetworkStatusBanner(),
                const _OrderWarningBanner(),
                Expanded(
                  child: Stack(
                    children: [
                      IndexedStack(
                        index: _currentIndex,
                        children: [
                          _lazyTab(
                            0,
                            () => _ShopTabView(
                              state: this,
                              cardBg: cardBg,
                              textColor: textColor,
                              accent: accent,
                              isDark: isDark,
                            ),
                          ),
                          _lazyTab(
                            1,
                            () => _CartTabView(
                              state: this,
                              cardBg: cardBg,
                              textColor: textColor,
                              accent: accent,
                              isDark: isDark,
                            ),
                          ),
                          _lazyTab(
                            2,
                            () => _OrdersTabView(
                              state: this,
                              cardBg: cardBg,
                              textColor: textColor,
                              accent: accent,
                              isDark: isDark,
                            ),
                          ),
                          _lazyTab(
                            3,
                            () => _ProfileTabView(
                              state: this,
                              cardBg: cardBg,
                              textColor: textColor,
                              accent: accent,
                              isDark: isDark,
                            ),
                          ),
                        ],
                      ),
                      if (_currentIndex == 0 && _showScrollToTop)
                        Selector<AppState, bool>(
                          selector: (_, s) => s.cartItems.isNotEmpty,
                          builder: (context, hasCart, _) {
                            return Positioned(
                              left: 16,
                              bottom: hasCart ? 84 : 18,
                              child: AnimatedOpacity(
                                duration: const Duration(milliseconds: 200),
                                opacity: _showScrollToTop ? 1.0 : 0.0,
                                child: FloatingActionButton.small(
                                  heroTag: 'scrollToTopBtn',
                                  backgroundColor: cardBg,
                                  foregroundColor: accent,
                                  elevation: 4,
                                  shape: CircleBorder(
                                    side: BorderSide(
                                        color: accent.withOpacity(0.5),
                                        width: 1.2),
                                  ),
                                  onPressed: () {
                                    HapticFeedback.lightImpact();
                                    scrollHomeToTop(animated: true);
                                  },
                                  child: const Icon(
                                      Icons.keyboard_arrow_up_rounded),
                                ),
                              ),
                            );
                          },
                        ),
                      if (_currentIndex == 0)
                        _FloatingCartPill(
                          accent: accent,
                          isDark: isDark,
                          formatPrice: _formatPrice,
                          onTap: () {
                            HapticFeedback.mediumImpact();
                            setState(() => _currentIndex = 1);
                          },
                        ),
                    ],
                  ),
                ),
              ],
            ),
            bottomNavigationBar: _buildBottomNav(context, cardBg, accent),
          ),
        ),
      ),
    );
  }

  PreferredSizeWidget _buildAppBar(
      BuildContext context, Color cardBg, Color accent, bool isDark) {
    final unreadCount =
        context.select<AppState, int>((s) => s.unreadNotificationsCount);

    // إعادة فحص صلاحية المندوب/المشرف من الواجهة الرئيسية نفسها (كان الفحص
    // الدوري لا يعمل إلا بعد فتح تبويب الحساب، فلا يظهر الزر أبداً قبل ذلك).
    final bool hasProfileForStaff =
        context.select<AppState, bool>((s) => s.userProfile != null);
    if (hasProfileForStaff && _detectedStaffRole == null) {
      _scheduleStaffRecheck(Provider.of<AppState>(context, listen: false));
    }
    // المندوب يُكشف مستقلاً (جلسة دخول باسم مستخدم / جلسة مصادقة / الهاتف)
    final bool courierLoggedIn =
        context.select<AppState, bool>((s) => s.currentCourier != null);
    if (hasProfileForStaff || courierLoggedIn) {
      _scheduleCourierProbe(Provider.of<AppState>(context, listen: false));
    }

    return AppBar(
      backgroundColor: cardBg,
      elevation: 2,
      title: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () {
          HapticFeedback.selectionClick();
          _resetToHomeView(clearSearch: true, animateScroll: true);
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 40,
                height: 40,
                child: FittedBox(
                  child: FastAppLogo(),
                ),
              ),
              const SizedBox(width: 10),
              Text(
                'FAST – تعز',
                style: TextStyle(
                    color: accent, fontSize: 16, fontWeight: FontWeight.bold),
              ),
            ],
          ),
        ),
      ),
      actions: [
        // زر المشرف (إن تعرّف عليه الخادم)
        if (_detectedStaffRole == 'admin')
          IconButton(
            icon: const Icon(Icons.admin_panel_settings_rounded,
                color: Colors.lightBlueAccent, size: 28),
            tooltip: 'لوحة الإدارة',
            onPressed: () {
              HapticFeedback.selectionClick();
              _openDetectedStaffPanel(
                context,
                Provider.of<AppState>(context, listen: false),
              );
            },
          ),
        // زر المندوب: مستقل عن المشرف (قد يكون الشخص الاثنين معاً)
        if (_detectedStaffRole == 'courier' || _staffIsCourier)
          IconButton(
            icon: const Icon(Icons.delivery_dining_rounded,
                color: Colors.greenAccent, size: 28),
            tooltip: 'لوحة المندوب',
            onPressed: () {
              HapticFeedback.selectionClick();
              _openCourierPanel(
                context,
                Provider.of<AppState>(context, listen: false),
              );
            },
          ),
        IconButton(
          icon: const Icon(Icons.favorite, color: Colors.redAccent, size: 24),
          tooltip: 'المفضلة',
          onPressed: () {
            HapticFeedback.selectionClick();
            Navigator.push(
              context,
              PageRouteBuilder(
                pageBuilder: (context, animation, secondaryAnimation) =>
                    const FavoritesScreen(),
                transitionsBuilder:
                    (context, animation, secondaryAnimation, child) {
                  return FadeTransition(opacity: animation, child: child);
                },
              ),
            );
          },
        ),
        Stack(
          alignment: Alignment.center,
          children: [
            IconButton(
              icon: Icon(
                _isSearching ? Icons.search_off_rounded : Icons.search,
                color: accent,
                size: 24,
              ),
              tooltip: 'البحث والأقسام',
              onPressed: () {
                HapticFeedback.selectionClick();
                setState(() {
                  _currentIndex = 0;
                  _isSearching = !_isSearching;
                  if (!_isSearching) {
                    _clearSearchState();
                    _searchScope = 'all';
                  }
                });
                if (_isSearching) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) {
                      FocusScope.of(context).requestFocus(_searchFocusNode);
                    }
                  });
                }
              },
            ),
            if (_searchController.text.trim().isNotEmpty ||
                _searchScope != 'all')
              Positioned(
                top: 9,
                right: 9,
                child: Container(
                  width: 8,
                  height: 8,
                  decoration: const BoxDecoration(
                    color: Colors.greenAccent,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
          ],
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_showPopupBadge)
              ScaleTransition(
                scale: _popupScaleAnimation,
                child: GestureDetector(
                  onTap: () {
                    _handleNotificationTap(context, {
                      'title': _latestNotificationText,
                      'message': _latestNotificationText,
                    });
                  },
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    margin: const EdgeInsets.only(left: 4),
                    decoration: BoxDecoration(
                      color: accent,
                      borderRadius: BorderRadius.circular(14),
                      boxShadow: [
                        BoxShadow(
                          color: accent.withOpacity(0.5),
                          blurRadius: 6,
                          offset: const Offset(0, 2),
                        ),
                      ],
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.bolt,
                            size: 14,
                            color: isDark ? Colors.black : Colors.white),
                        const SizedBox(width: 4),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 150),
                          child: Text(
                            _latestNotificationText,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: isDark ? Colors.black : Colors.white,
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            Stack(
              alignment: Alignment.center,
              children: [
                IconButton(
                  icon: Icon(Icons.notifications_rounded,
                      color: accent, size: 26),
                  tooltip: 'الإشعارات والتنبيهات',
                  onPressed: () {
                    HapticFeedback.selectionClick();
                    Navigator.push(
                      context,
                      PageRouteBuilder(
                        pageBuilder: (context, animation, secondaryAnimation) =>
                            const NotificationsScreen(),
                        transitionsBuilder:
                            (context, animation, secondaryAnimation, child) {
                          return FadeTransition(opacity: animation, child: child);
                        },
                      ),
                    );
                  },
                ),
                if (unreadCount > 0)
                  Positioned(
                    top: 8,
                    right: 8,
                    child: Container(
                      padding: const EdgeInsets.all(4),
                      decoration: const BoxDecoration(
                        color: Colors.red,
                        shape: BoxShape.circle,
                      ),
                      constraints: const BoxConstraints(
                        minWidth: 18,
                        minHeight: 18,
                      ),
                      child: Text(
                        '$unreadCount',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                        ),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildBottomNav(BuildContext context, Color cardBg, Color accent) {
    final cartCount =
        context.select<AppState, int>((s) => s.totalCartItemsCount);

    return BottomNavigationBar(
      currentIndex: _currentIndex,
      onTap: (index) {
        HapticFeedback.selectionClick();
        if (index == 0) {
          _resetToHomeView(clearSearch: true, animateScroll: true);
          return;
        }
        final appState = Provider.of<AppState>(context, listen: false);
        if (index == 1 && appState.userProfile == null) {
          Navigator.push(
            context,
            PageRouteBuilder(
              pageBuilder: (context, animation, secondaryAnimation) =>
                  PhoneAuthScreen(
                onLoginSuccess: () {
                  Navigator.pop(context);
                  setState(() => _currentIndex = 1);
                },
              ),
              transitionsBuilder:
                  (context, animation, secondaryAnimation, child) {
                return FadeTransition(opacity: animation, child: child);
              },
            ),
          );
          _showCleanSnackBar(
              context, 'يجب تسجيل الدخول برقم الهاتف للوصول إلى السلة');
          return;
        }
        setState(() => _currentIndex = index);
      },
      backgroundColor: cardBg,
      selectedItemColor: accent,
      unselectedItemColor: Colors.grey,
      type: BottomNavigationBarType.fixed,
      items: [
        const BottomNavigationBarItem(
            icon: Icon(Icons.home_filled), label: 'الرئيسية'),
        BottomNavigationBarItem(
          icon: Stack(
            children: [
              const Icon(Icons.shopping_cart),
              if (cartCount > 0)
                Positioned(
                  right: 0,
                  top: 0,
                  child: Container(
                    padding: const EdgeInsets.all(2),
                    decoration: const BoxDecoration(
                        color: Colors.red, shape: BoxShape.circle),
                    constraints:
                        const BoxConstraints(minWidth: 16, minHeight: 16),
                    child: Text(
                      '$cartCount',
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.bold),
                      textAlign: TextAlign.center,
                    ),
                  ),
                ),
            ],
          ),
          label: 'السلة',
        ),
        const BottomNavigationBarItem(
            icon: Icon(Icons.receipt_long), label: 'طلباتي'),
        const BottomNavigationBarItem(icon: Icon(Icons.person), label: 'حسابي'),
      ],
    );
  }

  void _showContactUsDialog(
      BuildContext context, AppState appState, Color cardBg, Color textColor) {
    final accent = _accent(appState);
    showDialog(
      context: context,
      builder: (context) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          backgroundColor: cardBg,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: Row(
            children: [
              Icon(Icons.headset_mic, color: accent),
              const SizedBox(width: 10),
              Text('خدمة العملاء والتواصل',
                  style: TextStyle(
                      color: accent, fontSize: 16, fontWeight: FontWeight.bold)),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                  'تواصل معنا عبر خدمة العملاء لأي استفسار أو مساعدة:',
                  style: TextStyle(color: Colors.grey, fontSize: 13)),
              const SizedBox(height: 20),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.green,
                  foregroundColor: Colors.white,
                  minimumSize: const Size(double.infinity, 48),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10)),
                ),
                onPressed: () => _launchWhatsApp(
                    message:
                        'مرحباً، أستفسر عن خدمات التوصيل في تطبيق FAST'),
                icon: const Icon(Icons.chat, color: Colors.white),
                label: const Text(
                    'خدمة العملاء واتساب ($_supportPhoneDisplay)',
                    style: TextStyle(fontWeight: FontWeight.bold)),
              ),
              const SizedBox(height: 12),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.blueGrey[800],
                  foregroundColor: Colors.white,
                  minimumSize: const Size(double.infinity, 48),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10)),
                ),
                onPressed: _launchPhoneCall,
                icon: Icon(Icons.phone, color: accent),
                label: const Text(
                    'اتصل بخدمة العملاء ($_supportPhoneDisplay)',
                    style: TextStyle(fontWeight: FontWeight.bold)),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('إغلاق', style: TextStyle(color: Colors.grey)),
            ),
          ],
        ),
      ),
    );
  }

  void showExitConfirmationDialog(
      BuildContext context, AppState appState, Color cardBg, Color textColor) {
    final accent = _accent(appState);
    showDialog(
      context: context,
      builder: (context) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          backgroundColor: cardBg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: accent.withOpacity(0.3)),
          ),
          title: Row(
            children: [
              Icon(Icons.exit_to_app, color: accent),
              const SizedBox(width: 10),
              Text('تأكيد الخروج',
                  style: TextStyle(
                      color: accent, fontSize: 16, fontWeight: FontWeight.bold)),
            ],
          ),
          content: Text(
            'هل أنت متأكد أنك تريد الخروج من تطبيق FAST؟',
            style: TextStyle(color: textColor, fontSize: 14),
          ),
          actions: [
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: accent),
              onPressed: () {
                Navigator.pop(context);
                SystemNavigator.pop();
              },
              child: Text('نعم',
                  style: TextStyle(
                      color: appState.isDarkMode ? Colors.black : Colors.white,
                      fontWeight: FontWeight.bold)),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('إغلاق', style: TextStyle(color: Colors.grey)),
            ),
          ],
        ),
      ),
    );
  }

  void _showHowToUseDialog(
      BuildContext context, AppState appState, Color cardBg, Color textColor) {
    final accent = _accent(appState);
    showDialog(
      context: context,
      builder: (context) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          backgroundColor: cardBg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: accent.withOpacity(0.4)),
          ),
          title: Row(
            children: [
              Icon(Icons.help_center, color: accent, size: 28),
              const SizedBox(width: 10),
              Text('كيفية استخدام تطبيق FAST',
                  style: TextStyle(
                      color: accent, fontSize: 16, fontWeight: FontWeight.bold)),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildInstructionStep(
                  '1. تصفح المنتجات أو اطلب خدمة "وصل لي"',
                  'اختر قسمك المفضل أو استخدم خدمة "وصل لي" لتحديد مكان الاستلام والتوصيل وتفاصيل شحنتك الخاصة.',
                  textColor,
                  accent,
                ),
                const Divider(color: Colors.white12, height: 16),
                _buildInstructionStep(
                  '2. تحديد الموقع وإرسال الطلب',
                  'أضف منتجاتك للسلة أو أرسل تفاصيل التوصيل الخاص، حدد عنوانك بدقة، ثم اضغط على "تأكيد وإرسال".',
                  textColor,
                  accent,
                ),
                const Divider(color: Colors.white12, height: 16),
                _buildInstructionStep(
                  '3. مراجعة التسعيرة من الإدارة والمندوب',
                  'ستقوم الإدارة بتحديد رسوم التوصيل (ويحدد المندوب أسعار الأصناف التي تسعّر لاحقاً)، وستظهر لك نافذة للموافقة أو الرفض.',
                  textColor,
                  accent,
                ),
                const Divider(color: Colors.white12, height: 16),
                _buildInstructionStep(
                  '4. تعيين المندوب والتوصيل الفوري',
                  'بعد موافقتك، سيتم تعيين مندوب لتوصيل طلبك. يمكنك متابعة توضيحات حالة الطلب خطوة بخطوة حتى يصل باب منزلك.',
                  textColor,
                  accent,
                ),
              ],
            ),
          ),
          actions: [
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: accent,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10)),
              ),
              onPressed: () => Navigator.pop(context),
              child: Text('فهمت، شكراً',
                  style: TextStyle(
                      color: appState.isDarkMode ? Colors.black : Colors.white,
                      fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInstructionStep(
      String title, String desc, Color textColor, Color accent) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title,
            style: TextStyle(
                color: accent, fontWeight: FontWeight.bold, fontSize: 14)),
        const SizedBox(height: 4),
        Text(desc,
            style: TextStyle(
                color: textColor.withOpacity(0.8), fontSize: 12, height: 1.4)),
      ],
    );
  }

  bool _isCustomOrSpecialOrder(Map<dynamic, dynamic> order, String itemsText) {
    final trimmedItems = itemsText.trim();
    if (trimmedItems.startsWith('طلب خاص') ||
        trimmedItems.contains('[خدمة وصل لي الخاصة]') ||
        trimmedItems.contains('خدمة وصل لي') ||
        trimmedItems.contains('مكان الاستلام:')) {
      return true;
    }
    final orderType = (order['order_type'] ?? order['type'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    if (orderType == 'custom' ||
        orderType == 'special' ||
        orderType == 'custom_delivery' ||
        orderType == 'wasalli') {
      return true;
    }
    return false;
  }

  Map<String, dynamic> _resolveRestaurantOrderInfo(
      AppState appState, Map<dynamic, dynamic> order) {
    final String itemsText = extractOrderItemsDetails(order);
    if (_isCustomOrSpecialOrder(order, itemsText)) {
      return {
        'isRestaurant': false,
        'restaurantName': 'خدمة توصيل خاصة',
      };
    }

    String rawRestaurantName = (order['restaurant_name'] ??
            order['restaurantName'] ??
            order['store_name'] ??
            order['merchant_name'] ??
            '')
        .toString()
        .trim();

    if (rawRestaurantName == 'طلب خاص' ||
        rawRestaurantName.startsWith('طلب خاص')) {
      return {
        'isRestaurant': false,
        'restaurantName': 'خدمة توصيل خاصة',
      };
    }

    if (rawRestaurantName.isEmpty || rawRestaurantName == 'المطعم') {
      final rawDesc = (order['items_desc'] ??
              order['items_description'] ??
              order['details'] ??
              '')
          .toString();
      final prefixMatch =
          RegExp(r'\[(?:المطعم|المتجر|الطلب من)\s*:\s*([^\]]+)\]')
              .firstMatch(rawDesc);
      if (prefixMatch != null) {
        rawRestaurantName = prefixMatch.group(1)?.trim() ?? '';
      }
    }

    if (rawRestaurantName.isEmpty || rawRestaurantName == 'المطعم') {
      for (final item in appState.cartItems) {
        if (item.restaurantId.trim().isNotEmpty &&
            itemsText.contains(item.name)) {
          rawRestaurantName = item.restaurantId.trim();
          break;
        }
      }
    }

    if (rawRestaurantName.isEmpty || rawRestaurantName == 'المطعم') {
      for (final product in appState.products) {
        if (product.name.isNotEmpty && itemsText.contains(product.name)) {
          rawRestaurantName = product.restaurantName.trim();
          break;
        }
      }
    }

    bool belongsToRestaurantsCategory = false;
    if (rawRestaurantName.isNotEmpty) {
      final matchedStore = appState.restaurantsList.firstWhere(
        (r) =>
            (r['name'] ?? '').toString().trim().toLowerCase() ==
            rawRestaurantName.toLowerCase(),
        orElse: () => <String, dynamic>{},
      );
      final storeCat = (matchedStore['category'] ?? '').toString().trim();
      if (storeCat == 'المطاعم') {
        belongsToRestaurantsCategory = true;
      }
    }
    if (!belongsToRestaurantsCategory && rawRestaurantName.isNotEmpty) {
      belongsToRestaurantsCategory = appState.products.any((p) =>
          p.category.trim() == 'المطاعم' &&
          p.restaurantName.trim().toLowerCase() ==
              rawRestaurantName.toLowerCase());
    }

    final bool isRestaurant =
        belongsToRestaurantsCategory || appState.isRestaurantOrder(order);
    final String resolvedName =
        rawRestaurantName.isNotEmpty ? rawRestaurantName : 'متجر / مطعم FAST';
    return {
      'isRestaurant': isRestaurant,
      'restaurantName': resolvedName,
    };
  }

  Future<void> _showRatingDialog(
      BuildContext parentContext,
      AppState appState,
      String orderId,
      String courierName,
      Color cardBg,
      Color textColor) async {
    double rating = 5.0;
    bool isSubmitting = false;
    final TextEditingController commentController = TextEditingController();
    final accent = _accent(appState);
    try {
      await showDialog(
        context: parentContext,
        builder: (dialogContext) => StatefulBuilder(
          builder: (context, setDialogState) => Directionality(
            textDirection: TextDirection.rtl,
            child: AlertDialog(
              backgroundColor: cardBg,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16)),
              title: Row(
                children: [
                  Icon(Icons.star, color: accent),
                  const SizedBox(width: 8),
                  Text('تقييم المندوب ($courierName)',
                      style: TextStyle(
                          color: accent,
                          fontSize: 15,
                          fontWeight: FontWeight.bold)),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                      'كيف كانت تجربة التوصيل وسرعة الخدمة مع المندوب؟',
                      style: TextStyle(color: Colors.grey, fontSize: 13)),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: List.generate(5, (index) {
                      return IconButton(
                        icon: Icon(
                          index < rating ? Icons.star : Icons.star_border,
                          color: accent,
                          size: 32,
                        ),
                        onPressed: isSubmitting
                            ? null
                            : () {
                                setDialogState(() {
                                  rating = (index + 1).toDouble();
                                });
                              },
                      );
                    }),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: commentController,
                    style: TextStyle(color: textColor),
                    decoration: InputDecoration(
                      labelText: 'ملاحظات أو تعليق (اختياري)',
                      labelStyle: const TextStyle(color: Colors.grey),
                      border: const OutlineInputBorder(),
                      filled: true,
                      fillColor: appState.isDarkMode
                          ? const Color(0xFF121212)
                          : Colors.grey[100],
                    ),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: isSubmitting
                      ? null
                      : () => Navigator.of(dialogContext).pop(),
                  child:
                      const Text('إغلاق', style: TextStyle(color: Colors.grey)),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(backgroundColor: accent),
                  onPressed: isSubmitting
                      ? null
                      : () async {
                          setDialogState(() => isSubmitting = true);
                          try {
                            await appState.submitCourierRating(
                              orderId: orderId,
                              courierName: courierName,
                              rating: rating,
                              reviewText: commentController.text.trim(),
                            );
                            if (mounted) setState(() {});
                            if (dialogContext.mounted) {
                              Navigator.of(dialogContext).pop();
                            }
                            if (parentContext.mounted) {
                              _showCleanSnackBar(parentContext,
                                  'شكراً لك! تم إرسال تقييم المندوب بنجاح');
                            }
                          } catch (e) {
                            if (dialogContext.mounted) {
                              setDialogState(() => isSubmitting = false);
                            }
                            if (parentContext.mounted) {
                              _showCleanSnackBar(
                                parentContext,
                                e.toString().replaceAll('Exception: ', ''),
                                backgroundColor: Colors.redAccent,
                              );
                            }
                          }
                        },
                  child: isSubmitting
                      ? SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: appState.isDarkMode
                                ? Colors.black
                                : Colors.white,
                          ),
                        )
                      : Text('إرسال التقييم',
                          style: TextStyle(
                              color: appState.isDarkMode
                                  ? Colors.black
                                  : Colors.white,
                              fontWeight: FontWeight.bold)),
                ),
              ],
            ),
          ),
        ),
      );
    } finally {
      commentController.dispose();
    }
  }

  Future<void> _showRestaurantRatingDialog(
      BuildContext parentContext,
      AppState appState,
      String orderId,
      String restaurantName,
      Color cardBg,
      Color textColor) async {
    double rating = 5.0;
    bool isSubmitting = false;
    final TextEditingController commentController = TextEditingController();
    final accent = _accent(appState);
    try {
      await showDialog(
        context: parentContext,
        builder: (dialogContext) => StatefulBuilder(
          builder: (context, setDialogState) => Directionality(
            textDirection: TextDirection.rtl,
            child: AlertDialog(
              backgroundColor: cardBg,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16)),
              title: Row(
                children: [
                  Icon(Icons.restaurant_menu, color: accent),
                  const SizedBox(width: 8),
                  Text('تقييم مطعم ($restaurantName)',
                      style: TextStyle(
                          color: accent,
                          fontSize: 15,
                          fontWeight: FontWeight.bold)),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('كيف كانت جودة الطعام والوجبات من هذا المطعم؟',
                      style: TextStyle(color: Colors.grey, fontSize: 13)),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: List.generate(5, (index) {
                      return IconButton(
                        icon: Icon(
                          index < rating ? Icons.star : Icons.star_border,
                          color: accent,
                          size: 32,
                        ),
                        onPressed: isSubmitting
                            ? null
                            : () {
                                setDialogState(() {
                                  rating = (index + 1).toDouble();
                                });
                              },
                      );
                    }),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: commentController,
                    style: TextStyle(color: textColor),
                    decoration: InputDecoration(
                      labelText: 'ملاحظات عن الطعام (اختياري)',
                      labelStyle: const TextStyle(color: Colors.grey),
                      border: const OutlineInputBorder(),
                      filled: true,
                      fillColor: appState.isDarkMode
                          ? const Color(0xFF121212)
                          : Colors.grey[100],
                    ),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: isSubmitting
                      ? null
                      : () => Navigator.of(dialogContext).pop(),
                  child:
                      const Text('إغلاق', style: TextStyle(color: Colors.grey)),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(backgroundColor: accent),
                  onPressed: isSubmitting
                      ? null
                      : () async {
                          setDialogState(() => isSubmitting = true);
                          try {
                            await appState.submitRestaurantRating(
                              orderId: orderId,
                              rating: rating,
                              reviewText: commentController.text.trim(),
                              restaurantName: restaurantName,
                            );
                            unawaited(_fetchCustomerRatingsSummaries());
                            if (mounted) setState(() {});
                            if (dialogContext.mounted) {
                              Navigator.of(dialogContext).pop();
                            }
                            if (parentContext.mounted) {
                              _showCleanSnackBar(parentContext,
                                  'شكراً لك! تم إرسال تقييم المطعم بنجاح');
                            }
                          } catch (e) {
                            if (dialogContext.mounted) {
                              setDialogState(() => isSubmitting = false);
                            }
                            if (parentContext.mounted) {
                              _showCleanSnackBar(
                                parentContext,
                                e.toString().replaceAll('Exception: ', ''),
                                backgroundColor: Colors.redAccent,
                              );
                            }
                          }
                        },
                  child: isSubmitting
                      ? SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: appState.isDarkMode
                                ? Colors.black
                                : Colors.white,
                          ),
                        )
                      : Text('إرسال التقييم',
                          style: TextStyle(
                              color: appState.isDarkMode
                                  ? Colors.black
                                  : Colors.white,
                              fontWeight: FontWeight.bold)),
                ),
              ],
            ),
          ),
        ),
      );
    } finally {
      commentController.dispose();
    }
  }

  void _showEnterPriceDialog(
      BuildContext context, AppState appState, ProductModel product) {
    final TextEditingController priceController = TextEditingController();
    final GlobalKey<FormState> formKey = GlobalKey<FormState>();
    final accent = _accent(appState);
    showDialog(
      context: context,
      builder: (dialogCtx) => GestureDetector(
        onTap: () => FocusScope.of(dialogCtx).unfocus(),
        child: Directionality(
          textDirection: TextDirection.rtl,
          child: AlertDialog(
            backgroundColor:
                appState.isDarkMode ? const Color(0xFF1E1E1E) : Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(color: accent.withOpacity(0.4)),
            ),
            title: Row(
              children: [
                Icon(Icons.monetization_on, color: accent),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'إدخال السعر لـ ${product.name}',
                    style: TextStyle(
                      color:
                          appState.isDarkMode ? Colors.white : Colors.black87,
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
            content: Form(
              key: formKey,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'الرجاء إدخال السعر المطلوب (ر.ي) لتأكيد الإضافة إلى السلة:',
                    style: TextStyle(color: Colors.grey, fontSize: 13),
                  ),
                  const SizedBox(height: 14),
                  TextFormField(
                    controller: priceController,
                    keyboardType: TextInputType.number,
                    autofocus: true,
                    validator: (val) {
                      final parsed = double.tryParse(val?.trim() ?? '');
                      if (parsed == null || parsed <= 0) {
                        return 'أدخل سعراً صحيحاً أكبر من صفر';
                      }
                      return null;
                    },
                    style: TextStyle(
                        color:
                            appState.isDarkMode ? Colors.white : Colors.black87,
                        fontSize: 18,
                        fontWeight: FontWeight.bold),
                    decoration: InputDecoration(
                      labelText: 'السعر (ر.ي)*',
                      labelStyle: TextStyle(color: accent),
                      hintText: 'اكتب السعر هنا...',
                      hintStyle:
                          const TextStyle(color: Colors.grey, fontSize: 12),
                      filled: true,
                      fillColor: appState.isDarkMode
                          ? const Color(0xFF121212)
                          : Colors.grey[100],
                      border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12)),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogCtx),
                child: const Text('إغلاق', style: TextStyle(color: Colors.grey)),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: accent,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10)),
                ),
                onPressed: () {
                  if (formKey.currentState!.validate()) {
                    final double enteredPrice =
                        double.parse(priceController.text.trim());
                    appState.addToCart(CartItemModel(
                      id: '${product.id}-${DateTime.now().millisecondsSinceEpoch}',
                      name: '${product.name} (بسعر محدد)',
                      price: enteredPrice,
                      quantity: 1,
                      restaurantId: product.restaurantName.isNotEmpty
                          ? product.restaurantName
                          : 'قسم الخضار والفواكه',
                      imageUrl: product.imageUrl,
                    ));
                    Navigator.pop(dialogCtx);
                    HapticFeedback.lightImpact();
                    _showCleanSnackBar(context,
                        'تمت إضافة ${product.name} بسعر ${_formatPrice(enteredPrice)} ر.ي إلى السلة بنجاح');
                  }
                },
                child: Text('إضافة للسلة',
                    style: TextStyle(
                        color: appState.isDarkMode ? Colors.black : Colors.white,
                        fontWeight: FontWeight.bold)),
              ),
            ],
          ),
        ),
      ),
    ).whenComplete(() {
      priceController.dispose();
    });
  }

  void _showCheckoutDialog(
      BuildContext context, AppState appState, Color cardBg, Color textColor) {
    if (_isSubmittingCheckout) return;

    if (_isStoreClosedNow(appState)) {
      _showStoreClosedAlertDialog(context, appState, cardBg, textColor);
      return;
    }

    _syncLockedProfileControllers(appState, forceRefreshAddress: true);

    final String lockedName =
        (appState.userProfile?['name'] ?? _nameController.text)
            .toString()
            .trim();
    final String lockedPhone =
        (appState.userProfile?['phone'] ?? _phoneController.text)
            .toString()
            .trim();
    _nameController.text = lockedName;
    _phoneController.text = lockedPhone;

    final TextEditingController couponController = TextEditingController();
    final GlobalKey<FormState> sheetFormKey = GlobalKey<FormState>();
    final accent = _accent(appState);
    bool isSubmittingOrder = false;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      isDismissible: false,
      enableDrag: false,
      backgroundColor: Colors.transparent,
      builder: (ctx) => GestureDetector(
        onTap: () => FocusScope.of(ctx).unfocus(),
        child: StatefulBuilder(
          builder: (context, setDialogState) {
            final double subtotal = appState.totalAmount;
            final double discount = appState.couponDiscountAmount;
            final double finalTotal =
                (subtotal - discount) > 0 ? (subtotal - discount) : 0.0;
            final bool hasLinkedLocation = _selectedDeliveryLatLng != null ||
                _addressDescriptionController.text.trim().isNotEmpty;

            return PopScope(
              canPop: !isSubmittingOrder,
              child: Directionality(
                textDirection: TextDirection.rtl,
                child: Padding(
                  padding: EdgeInsets.only(
                    bottom: MediaQuery.of(context).viewInsets.bottom,
                  ),
                  child: Container(
                    constraints: BoxConstraints(
                      maxHeight: MediaQuery.of(context).size.height * 0.90,
                    ),
                    decoration: BoxDecoration(
                      color: cardBg,
                      borderRadius: const BorderRadius.vertical(
                        top: Radius.circular(24),
                      ),
                      border: Border(
                        top: BorderSide(
                            color: accent.withOpacity(0.5), width: 1.5),
                      ),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const SizedBox(height: 10),
                        Container(
                          width: 42,
                          height: 4,
                          decoration: BoxDecoration(
                            color: Colors.grey.withOpacity(0.45),
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Row(
                                children: [
                                  Icon(Icons.local_shipping_outlined,
                                      color: accent),
                                  const SizedBox(width: 8),
                                  Text(
                                    'بيانات التوصيل وطريقة الدفع',
                                    style: TextStyle(
                                      color: accent,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 16,
                                    ),
                                  ),
                                ],
                              ),
                              IconButton(
                                onPressed: isSubmittingOrder
                                    ? null
                                    : () => Navigator.pop(ctx),
                                icon:
                                    const Icon(Icons.close, color: Colors.grey),
                              ),
                            ],
                          ),
                        ),
                        const Divider(height: 1),
                        Flexible(
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.all(16),
                            child: Form(
                              key: sheetFormKey,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  TextFormField(
                                    controller: _nameController,
                                    readOnly: true,
                                    enabled: false,
                                    style: TextStyle(
                                        color: textColor,
                                        fontWeight: FontWeight.bold),
                                    validator: (val) {
                                      final t = (val ?? '').trim();
                                      if (t.isEmpty || t.length < 2) {
                                        return 'بيانات الاسم غير مكتملة في الحساب';
                                      }
                                      return null;
                                    },
                                    decoration: InputDecoration(
                                      labelText:
                                          'الاسم الكامل (مجمّد من الحساب)',
                                      labelStyle:
                                          const TextStyle(color: Colors.grey),
                                      prefixIcon: Icon(Icons.lock_outline,
                                          color: accent, size: 18),
                                      disabledBorder: OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(12),
                                        borderSide: BorderSide(
                                            color: accent.withOpacity(0.35)),
                                      ),
                                      filled: true,
                                      fillColor: appState.isDarkMode
                                          ? const Color(0xFF121212)
                                          : Colors.grey[200],
                                    ),
                                  ),
                                  const SizedBox(height: 12),
                                  TextFormField(
                                    controller: _phoneController,
                                    readOnly: true,
                                    enabled: false,
                                    keyboardType: TextInputType.phone,
                                    style: TextStyle(
                                        color: textColor,
                                        fontWeight: FontWeight.bold),
                                    validator: (val) {
                                      if (!_isValidYemenMobileDigits(val ?? '')) {
                                        return 'رقم الهاتف غير صالح أو غير موثق في الحساب';
                                      }
                                      return null;
                                    },
                                    decoration: InputDecoration(
                                      labelText:
                                          'رقم الهاتف (مجمّد من الحساب)',
                                      labelStyle:
                                          const TextStyle(color: Colors.grey),
                                      prefixIcon: Icon(Icons.lock_outline,
                                          color: accent, size: 18),
                                      disabledBorder: OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(12),
                                        borderSide: BorderSide(
                                            color: accent.withOpacity(0.35)),
                                      ),
                                      filled: true,
                                      fillColor: appState.isDarkMode
                                          ? const Color(0xFF121212)
                                          : Colors.grey[200],
                                    ),
                                  ),
                                  const SizedBox(height: 12),
                                  if (hasLinkedLocation)
                                    Container(
                                      margin: const EdgeInsets.only(bottom: 10),
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 12, vertical: 8),
                                      decoration: BoxDecoration(
                                        color: Colors.green.withOpacity(0.12),
                                        borderRadius: BorderRadius.circular(10),
                                        border: Border.all(
                                            color:
                                                Colors.green.withOpacity(0.4)),
                                      ),
                                      child: Row(
                                        children: [
                                          const Icon(Icons.check_circle,
                                              color: Colors.green, size: 18),
                                          const SizedBox(width: 8),
                                          Expanded(
                                            child: Text(
                                              _selectedDeliveryLatLng != null
                                                  ? 'تم ربط عنوانك وإحداثيات الخريطة المحفوظة تلقائياً'
                                                  : 'تم ربط عنوانك المحفوظ تلقائياً (يمكنك تعديله عبر الخريطة)',
                                              style: TextStyle(
                                                color: textColor,
                                                fontSize: 12,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  SizedBox(
                                    width: double.infinity,
                                    child: OutlinedButton.icon(
                                      style: OutlinedButton.styleFrom(
                                        foregroundColor: accent,
                                        side: BorderSide(color: accent),
                                        padding: const EdgeInsets.symmetric(
                                            vertical: 12),
                                        shape: RoundedRectangleBorder(
                                            borderRadius:
                                                BorderRadius.circular(12)),
                                      ),
                                      onPressed: isSubmittingOrder
                                          ? null
                                          : () async {
                                              final existingPoint =
                                                  _selectedDeliveryLatLng ??
                                                      _extractSavedCustomerLatLng(
                                                          appState);
                                              final existingAddr =
                                                  _addressDescriptionController
                                                          .text
                                                          .trim()
                                                          .isNotEmpty
                                                      ? _addressDescriptionController
                                                          .text
                                                          .trim()
                                                      : _extractSavedCustomerAddressText(
                                                          appState);
                                              final result =
                                                  await Navigator.push(
                                                context,
                                                PageRouteBuilder(
                                                  pageBuilder: (context,
                                                          animation,
                                                          secondaryAnimation) =>
                                                      MapLocationScreen(
                                                    initialPoint: existingPoint,
                                                    customerLocation:
                                                        existingPoint,
                                                    initialAddress:
                                                        existingAddr.isNotEmpty
                                                            ? existingAddr
                                                            : null,
                                                    showCourierLive: false,
                                                  ),
                                                  transitionsBuilder: (context,
                                                      animation,
                                                      secondaryAnimation,
                                                      child) {
                                                    return FadeTransition(
                                                        opacity: animation,
                                                        child: child);
                                                  },
                                                ),
                                              );
                                              if (result != null &&
                                                  result is Map) {
                                                final newAddr =
                                                    (result['address'] ?? '')
                                                        .toString()
                                                        .trim();
                                                final LatLng? newPoint =
                                                    result['latLng'] is LatLng
                                                        ? result['latLng']
                                                            as LatLng
                                                        : _parseLatLngFromText(
                                                            newAddr);

                                                setDialogState(() {
                                                  if (newAddr.isNotEmpty) {
                                                    _addressDescriptionController
                                                        .text = newAddr;
                                                  }
                                                  if (newPoint != null) {
                                                    _selectedDeliveryLatLng =
                                                        newPoint;
                                                  }
                                                });

                                                if (newAddr.isNotEmpty ||
                                                    newPoint != null) {
                                                  await _saveAndApplyCustomerAddress(
                                                    appState: appState,
                                                    addressText:
                                                        _addressDescriptionController
                                                            .text
                                                            .trim(),
                                                    latLng:
                                                        _selectedDeliveryLatLng,
                                                  );
                                                }
                                              }
                                            },
                                      icon: Icon(Icons.map, color: accent),
                                      label: Text(
                                          hasLinkedLocation
                                              ? 'تعديل أو إضافة عنوان جديد عبر الخريطة'
                                              : 'تحديد الموقع عبر الخريطة والـ GPS',
                                          style: const TextStyle(
                                              fontWeight: FontWeight.bold)),
                                    ),
                                  ),
                                  const SizedBox(height: 12),
                                  TextFormField(
                                    controller: _addressDescriptionController,
                                    enabled: !isSubmittingOrder,
                                    style: TextStyle(color: textColor),
                                    validator: (val) {
                                      final addr = (val ?? '').trim();
                                      if (addr.isEmpty) {
                                        return 'الرجاء إدخال العنوان التفصيلي';
                                      }
                                      if (addr.length < 3) {
                                        return 'يرجى كتابة عنوان واضح ومفصل';
                                      }
                                      return null;
                                    },
                                    decoration: InputDecoration(
                                      labelText: 'العنوان التفصيلي (تعز)*',
                                      labelStyle:
                                          const TextStyle(color: Colors.grey),
                                      border: OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                      filled: true,
                                      fillColor: appState.isDarkMode
                                          ? const Color(0xFF121212)
                                          : Colors.grey[100],
                                    ),
                                  ),
                                  const SizedBox(height: 16),
                                  Row(
                                    children: [
                                      Expanded(
                                        child: TextField(
                                          controller: couponController,
                                          enabled: !isSubmittingOrder,
                                          style: TextStyle(color: textColor),
                                          decoration: InputDecoration(
                                            labelText: 'كود الخصم (اختياري)',
                                            labelStyle: const TextStyle(
                                                color: Colors.grey),
                                            border: OutlineInputBorder(
                                              borderRadius:
                                                  BorderRadius.circular(12),
                                            ),
                                            filled: true,
                                            fillColor: appState.isDarkMode
                                                ? const Color(0xFF121212)
                                                : Colors.grey[100],
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      ElevatedButton(
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor: accent,
                                          foregroundColor: appState.isDarkMode
                                              ? Colors.black
                                              : Colors.white,
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 16, vertical: 16),
                                          shape: RoundedRectangleBorder(
                                              borderRadius:
                                                  BorderRadius.circular(12)),
                                        ),
                                        onPressed: isSubmittingOrder
                                            ? null
                                            : () async {
                                                final String msg = await appState
                                                    .applyCouponCode(
                                                        couponController.text,
                                                        appState.totalAmount);
                                                setDialogState(() {});
                                                if (context.mounted) {
                                                  _showCleanSnackBar(
                                                      context, msg);
                                                }
                                              },
                                        child: const Text('تطبيق',
                                            style: TextStyle(
                                                fontWeight: FontWeight.bold)),
                                      ),
                                    ],
                                  ),
                                  if (appState.activeCouponCode != null) ...[
                                    const SizedBox(height: 6),
                                    Row(
                                      mainAxisAlignment:
                                          MainAxisAlignment.spaceBetween,
                                      children: [
                                        Text(
                                            'تم تطبيق الكوبون: ${appState.activeCouponCode} (خصم: ${_formatPrice(discount)} ر.ي)',
                                            style: const TextStyle(
                                                color: Colors.greenAccent,
                                                fontSize: 12,
                                                fontWeight: FontWeight.bold)),
                                        TextButton(
                                          onPressed: isSubmittingOrder
                                              ? null
                                              : () {
                                                  appState.removeCoupon();
                                                  setDialogState(() {});
                                                },
                                          child: const Text('إزالة',
                                              style: TextStyle(
                                                  color: Colors.redAccent,
                                                  fontSize: 12)),
                                        ),
                                      ],
                                    ),
                                  ],
                                  const SizedBox(height: 12),
                                  Container(
                                    padding: const EdgeInsets.all(12),
                                    decoration: BoxDecoration(
                                      color: appState.isDarkMode
                                          ? const Color(0xFF121212)
                                          : Colors.grey[100],
                                      borderRadius: BorderRadius.circular(12),
                                      border: Border.all(
                                          color: Colors.grey.withOpacity(0.25)),
                                    ),
                                    child: Column(
                                      children: [
                                        Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.spaceBetween,
                                          children: [
                                            const Text('مجموع المنتجات:',
                                                style: TextStyle(
                                                    color: Colors.grey,
                                                    fontSize: 12.5)),
                                            Text('${_formatPrice(subtotal)} ر.ي',
                                                style: TextStyle(
                                                    color: textColor,
                                                    fontSize: 12.5,
                                                    fontWeight:
                                                        FontWeight.w600)),
                                          ],
                                        ),
                                        if (discount > 0) ...[
                                          const SizedBox(height: 4),
                                          Row(
                                            mainAxisAlignment:
                                                MainAxisAlignment.spaceBetween,
                                            children: [
                                              const Text('الخصم:',
                                                  style: TextStyle(
                                                      color: Colors.green,
                                                      fontSize: 12.5)),
                                              Text(
                                                  '- ${_formatPrice(discount)} ر.ي',
                                                  style: const TextStyle(
                                                      color: Colors.green,
                                                      fontSize: 12.5,
                                                      fontWeight:
                                                          FontWeight.bold)),
                                            ],
                                          ),
                                        ],
                                        const Divider(height: 12),
                                        Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.spaceBetween,
                                          children: [
                                            Text('صافي المنتجات:',
                                                style: TextStyle(
                                                    color: textColor,
                                                    fontSize: 13.5,
                                                    fontWeight:
                                                        FontWeight.bold)),
                                            Text(
                                                '${_formatPrice(finalTotal)} ر.ي',
                                                style: TextStyle(
                                                    color: accent,
                                                    fontSize: 14.5,
                                                    fontWeight:
                                                        FontWeight.bold)),
                                          ],
                                        ),
                                        const SizedBox(height: 6),
                                        Text(
                                          'تنبيه: الأصناف المسعّرة لاحقاً يتم تحديد سعرها من المندوب قبل اعتماد الإجمالي النهائي.',
                                          style: TextStyle(
                                            color: accent,
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(height: 12),
                                  Container(
                                    padding: const EdgeInsets.all(10),
                                    decoration: BoxDecoration(
                                      color: accent.withOpacity(0.1),
                                      borderRadius: BorderRadius.circular(12),
                                      border: Border.all(
                                          color: accent.withOpacity(0.4)),
                                    ),
                                    child: Row(
                                      mainAxisAlignment:
                                          MainAxisAlignment.spaceBetween,
                                      children: [
                                        Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text('حساب الكريمي (حاسب):',
                                                style: TextStyle(
                                                    color: accent,
                                                    fontSize: 11,
                                                    fontWeight:
                                                        FontWeight.bold)),
                                            Text(_karimiAccountNumber,
                                                style: TextStyle(
                                                    color: textColor,
                                                    fontSize: 14,
                                                    fontWeight:
                                                        FontWeight.bold)),
                                          ],
                                        ),
                                        IconButton(
                                          icon: Icon(Icons.copy,
                                              color: accent, size: 20),
                                          tooltip: 'نسخ رقم الحساب',
                                          onPressed: () {
                                            Clipboard.setData(
                                                const ClipboardData(
                                                    text: _karimiAccountNumber));
                                            _showCleanSnackBar(context,
                                                'تم نسخ رقم حاسب الكريمي ($_karimiAccountNumber) بنجاح');
                                          },
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(height: 12),
                                  Text('اختر طريقة الدفع:',
                                      style: TextStyle(
                                          color: accent,
                                          fontWeight: FontWeight.bold,
                                          fontSize: 14)),
                                  const SizedBox(height: 8),
                                  DropdownButtonFormField<String>(
                                    value: _selectedPaymentMethod,
                                    dropdownColor: cardBg,
                                    style: TextStyle(color: textColor),
                                    decoration: InputDecoration(
                                      border: OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                      filled: true,
                                      fillColor: appState.isDarkMode
                                          ? const Color(0xFF121212)
                                          : Colors.grey[100],
                                    ),
                                    items: const [
                                      DropdownMenuItem(
                                          value: 'cash',
                                          child: Text(
                                              'الدفع نقداً عند الاستلام فقط')),
                                    ],
                                    onChanged: isSubmittingOrder
                                        ? null
                                        : (val) {
                                            if (val != null) {
                                              setDialogState(() {
                                                _selectedPaymentMethod = val;
                                              });
                                            }
                                          },
                                  ),
                                  const SizedBox(height: 18),
                                  Row(
                                    children: [
                                      Expanded(
                                        child: OutlinedButton(
                                          style: OutlinedButton.styleFrom(
                                            foregroundColor: Colors.grey,
                                            minimumSize: const Size(0, 48),
                                            shape: RoundedRectangleBorder(
                                              borderRadius:
                                                  BorderRadius.circular(12),
                                            ),
                                          ),
                                          onPressed: isSubmittingOrder
                                              ? null
                                              : () => Navigator.pop(ctx),
                                          child: const Text('إغلاق'),
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        flex: 2,
                                        child: ElevatedButton(
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor: accent,
                                            foregroundColor: appState.isDarkMode
                                                ? Colors.black
                                                : Colors.white,
                                            minimumSize: const Size(0, 48),
                                            shape: RoundedRectangleBorder(
                                                borderRadius:
                                                    BorderRadius.circular(12)),
                                          ),
                                          onPressed: (isSubmittingOrder ||
                                                  _isSubmittingCheckout)
                                              ? null
                                              : () async {
                                                  if (_isStoreClosedNow(
                                                      appState)) {
                                                    if (Navigator.canPop(ctx)) {
                                                      Navigator.pop(ctx);
                                                    }
                                                    if (this.context.mounted) {
                                                      await _showStoreClosedAlertDialog(
                                                          this.context,
                                                          appState,
                                                          cardBg,
                                                          textColor);
                                                    }
                                                    return;
                                                  }

                                                  if (!(sheetFormKey
                                                          .currentState
                                                          ?.validate() ??
                                                      false)) {
                                                    return;
                                                  }
                                                  final verifiedName =
                                                      (appState.userProfile?[
                                                                  'name'] ??
                                                              lockedName)
                                                          .toString()
                                                          .trim();
                                                  final rawPhone =
                                                      (appState.userProfile?[
                                                                  'phone'] ??
                                                              lockedPhone)
                                                          .toString()
                                                          .trim();
                                                  final verifiedPhone =
                                                      _normalizeYemenDigits(
                                                          rawPhone);
                                                  if (verifiedName.length < 2 ||
                                                      !_isValidYemenMobileDigits(
                                                          verifiedPhone)) {
                                                    _showCleanSnackBar(
                                                      this.context,
                                                      'تعذر إرسال الطلب: الاسم أو رقم الهاتف المسجل في الحساب غير صالح.',
                                                      backgroundColor:
                                                          Colors.redAccent,
                                                    );
                                                    return;
                                                  }
                                                  if (appState
                                                      .cartItems.isEmpty) {
                                                    _showCleanSnackBar(
                                                      this.context,
                                                      'السلة فارغة، أضف منتجات أولاً.',
                                                      backgroundColor:
                                                          Colors.redAccent,
                                                    );
                                                    return;
                                                  }
                                                  _isSubmittingCheckout = true;
                                                  setDialogState(() =>
                                                      isSubmittingOrder = true);

                                                  try {
                                                    await appState
                                                        .fetchStoreSettings();
                                                  } catch (_) {}

                                                  if (_isStoreClosedNow(
                                                      appState)) {
                                                    _isSubmittingCheckout =
                                                        false;
                                                    if (Navigator.canPop(ctx)) {
                                                      Navigator.pop(ctx);
                                                    }
                                                    if (this.context.mounted) {
                                                      await _showStoreClosedAlertDialog(
                                                          this.context,
                                                          appState,
                                                          cardBg,
                                                          textColor);
                                                    }
                                                    return;
                                                  }

                                                  final storeNames = appState
                                                      .cartItems
                                                      .map((e) => e.restaurantId
                                                          .trim())
                                                      .where((s) => s.isNotEmpty)
                                                      .toSet()
                                                      .toList();
                                                  final storeHeader = storeNames
                                                          .isNotEmpty
                                                      ? '[المطعم: ${storeNames.join(' + ')}] '
                                                      : '';

                                                  final itemsLines = appState
                                                      .cartItems
                                                      .map((item) {
                                                    final itemStore =
                                                        item.restaurantId.trim();
                                                    final storeSuffix =
                                                        itemStore.isNotEmpty
                                                            ? ' — [$itemStore]'
                                                            : '';
                                                    return item.isVariablePrice
                                                        ? '${item.name}$storeSuffix × ${item.quantity}'
                                                        : '${item.name}$storeSuffix × ${item.quantity} (${_formatPrice(item.lineTotal)} ر.ي)';
                                                  }).join(' / ');

                                                  final itemsDescription =
                                                      '$storeHeader$itemsLines';

                                                  final double
                                                      finalAmountToPay =
                                                      appState.totalAmount -
                                                          appState
                                                              .couponDiscountAmount;
                                                  final rawAddress =
                                                      _addressDescriptionController
                                                          .text
                                                          .trim();
                                                  final resolvedPoint =
                                                      _selectedDeliveryLatLng ??
                                                          _extractSavedCustomerLatLng(
                                                              appState);
                                                  final coordsSuffix = resolvedPoint !=
                                                          null
                                                      ? ' (${resolvedPoint.latitude.toStringAsFixed(6)}, ${resolvedPoint.longitude.toStringAsFixed(6)})'
                                                      : '';
                                                  final finalAddress =
                                                      (resolvedPoint != null &&
                                                              !rawAddress.contains(
                                                                  resolvedPoint
                                                                      .latitude
                                                                      .toStringAsFixed(4)))
                                                          ? '$rawAddress$coordsSuffix'
                                                          : rawAddress;

                                                  try {
                                                    await appState.createOrder(
                                                      customerName: verifiedName,
                                                      phone: verifiedPhone,
                                                      address: finalAddress,
                                                      itemsDesc:
                                                          itemsDescription
                                                                  .isNotEmpty
                                                              ? itemsDescription
                                                              : 'طلب عام من السلة',
                                                      productsTotal:
                                                          finalAmountToPay > 0
                                                              ? finalAmountToPay
                                                              : 0.0,
                                                      paymentMethod:
                                                          _selectedPaymentMethod,
                                                      paymentAccount: 'نقدي',
                                                    );
                                                    if (!mounted) return;
                                                    if (appState
                                                        .cartItems.isNotEmpty) {
                                                      _showCleanSnackBar(
                                                        this.context,
                                                        'لم يتم اعتماد الطلب بعد، تأكد من اتصال الإنترنت وحاول مرة أخرى.',
                                                        backgroundColor:
                                                            Colors.orange,
                                                      );
                                                      return;
                                                    }
                                                    if (Navigator.canPop(ctx)) {
                                                      Navigator.pop(ctx);
                                                    }
                                                    setState(() =>
                                                        _currentIndex = 2);
                                                    final rawCreatedRef = appState
                                                            .lastOrderTrackingCode ??
                                                        (appState.customerOrders
                                                                .isNotEmpty
                                                            ? appState
                                                                .customerOrders
                                                                .first['id']
                                                            : null);
                                                    final formattedCreatedCode =
                                                        rawCreatedRef != null
                                                            ? formatUnifiedOrderCode(
                                                                rawCreatedRef,
                                                                isAdmin: false)
                                                            : '—';
                                                    _showCleanSnackBar(
                                                      this.context,
                                                      'تم إرسال الطلب بنجاح. رمز المتابعة: $formattedCreatedCode',
                                                    );
                                                  } catch (e) {
                                                    if (mounted) {
                                                      _showCleanSnackBar(
                                                        this.context,
                                                        'تعذر إرسال الطلب: ${e.toString().replaceAll('Exception: ', '')}',
                                                        backgroundColor:
                                                            Colors.redAccent,
                                                      );
                                                    }
                                                  } finally {
                                                    _isSubmittingCheckout =
                                                        false;
                                                    if (ctx.mounted) {
                                                      setDialogState(() =>
                                                          isSubmittingOrder =
                                                              false);
                                                    }
                                                  }
                                                },
                                          child: Text(
                                            isSubmittingOrder
                                                ? 'جاري الإرسال...'
                                                : 'تأكيد وإرسال',
                                            style: const TextStyle(
                                                fontWeight: FontWeight.bold,
                                                fontSize: 15),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    ).whenComplete(() {
      couponController.dispose();
    });
  }

  void _handleProductTapOrAdd(
      BuildContext context, AppState appState, ProductModel product) async {
    if (_isManualPriceProduct(product)) {
      _showEnterPriceDialog(context, appState, product);
      return;
    }
    await appState.fetchProductModifiers(product.id);
    if (!context.mounted) return;
    if (appState.productModifiers.isEmpty) {
      final bool isLaterPriced = _isLaterPricedProduct(product);
      final double itemCartPrice = isLaterPriced ? 0.0 : product.price;
      appState.addToCart(CartItemModel(
        id: product.id,
        name: product.name,
        price: itemCartPrice,
        quantity: 1,
        restaurantId: product.restaurantName,
        imageUrl: product.imageUrl,
        isVariablePrice: isLaterPriced,
      ));
      HapticFeedback.lightImpact();
      _showCleanSnackBar(
        context,
        isLaterPriced
            ? 'تمت إضافة ${product.name} للسلة (السعر يحدد لاحقاً من المندوب)'
            : 'تمت إضافة ${product.name} للسلة بنجاح',
        duration: const Duration(milliseconds: 900),
      );
    } else {
      _showProductModifiersDialog(context, appState, product);
    }
  }

  void _showProductModifiersDialog(
      BuildContext context, AppState appState, ProductModel product) {
    final Set<String> selectedModifiers = {};
    double additionalTotalPrice = 0.0;
    final accent = _accent(appState);
    showDialog(
      context: context,
      builder: (context) => GestureDetector(
        onTap: () => FocusScope.of(context).unfocus(),
        child: StatefulBuilder(
          builder: (context, setDialogState) => Directionality(
            textDirection: TextDirection.rtl,
            child: AlertDialog(
              backgroundColor:
                  appState.isDarkMode ? const Color(0xFF1E1E1E) : Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
                side: BorderSide(color: accent.withOpacity(0.4)),
              ),
              title: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      product.name,
                      style: TextStyle(
                        color:
                            appState.isDarkMode ? Colors.white : Colors.black87,
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, color: Colors.grey),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
              content: SizedBox(
                width: double.maxFinite,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (product.imageUrl.isNotEmpty)
                        Center(
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(12),
                            child: CachedNetworkImage(
                              imageUrl: product.imageUrl,
                              height: 100,
                              width: 100,
                              fit: BoxFit.cover,
                              memCacheWidth: 220,
                              memCacheHeight: 220,
                              placeholder: (context, url) => Center(
                                  child: CircularProgressIndicator(
                                      color: accent)),
                              errorWidget: (context, url, error) =>
                                  Icon(Icons.fastfood, size: 50, color: accent),
                            ),
                          ),
                        ),
                      const SizedBox(height: 12),
                      Center(
                        child: Text(
                          product.description.isNotEmpty
                              ? product.description
                              : 'اختر الإضافات المناسبة:',
                          style:
                              const TextStyle(color: Colors.grey, fontSize: 13),
                          textAlign: TextAlign.center,
                        ),
                      ),
                      const Divider(color: Colors.grey, height: 20),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 180),
                        child: ListView.builder(
                          shrinkWrap: true,
                          itemCount: appState.productModifiers.length,
                          itemBuilder: (context, index) {
                            final mod = appState.productModifiers[index];
                            final modName = mod['option_name']?.toString() ?? '';
                            final double modPrice = double.tryParse(
                                    mod['additional_price']?.toString() ??
                                        '0') ??
                                0.0;
                            final bool isSelected =
                                selectedModifiers.contains(modName);
                            return CheckboxListTile(
                              activeColor: accent,
                              checkColor: appState.isDarkMode
                                  ? Colors.black
                                  : Colors.white,
                              controlAffinity: ListTileControlAffinity.leading,
                              title: Text(
                                modName,
                                style: TextStyle(
                                    color: appState.isDarkMode
                                        ? Colors.white70
                                        : Colors.black87,
                                    fontSize: 14),
                              ),
                              subtitle: modPrice > 0
                                  ? Text('+${_formatPrice(modPrice)} ر.ي',
                                      style: TextStyle(
                                          color: accent, fontSize: 12))
                                  : null,
                              value: isSelected,
                              onChanged: (bool? value) {
                                setDialogState(() {
                                  if (value == true) {
                                    selectedModifiers.add(modName);
                                    additionalTotalPrice += modPrice;
                                  } else {
                                    selectedModifiers.remove(modName);
                                    additionalTotalPrice -= modPrice;
                                  }
                                });
                              },
                            );
                          },
                        ),
                      ),
                      const Divider(color: Colors.grey, height: 20),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text('السعر الإجمالي:',
                              style:
                                  TextStyle(color: Colors.grey, fontSize: 13)),
                          Text(
                            '${_formatPrice(product.price + additionalTotalPrice)} ر.ي',
                            style: TextStyle(
                                color: accent,
                                fontWeight: FontWeight.bold,
                                fontSize: 16),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              actionsAlignment: MainAxisAlignment.spaceBetween,
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('إغلاق', style: TextStyle(color: Colors.grey)),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: accent,
                    foregroundColor:
                        appState.isDarkMode ? Colors.black : Colors.white,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10)),
                  ),
                  onPressed: () {
                    String finalProductName = product.name;
                    if (selectedModifiers.isNotEmpty) {
                      finalProductName +=
                          ' (الإضافات: ${selectedModifiers.join(', ')})';
                    }
                    appState.addToCart(CartItemModel(
                      id: '${product.id}-${DateTime.now().millisecondsSinceEpoch}',
                      name: finalProductName,
                      price: product.isVariablePrice
                          ? 0.0
                          : product.price + additionalTotalPrice,
                      quantity: 1,
                      restaurantId: product.restaurantName,
                      imageUrl: product.imageUrl,
                      isVariablePrice: product.isVariablePrice,
                    ));
                    Navigator.pop(context);
                    HapticFeedback.lightImpact();
                    _showCleanSnackBar(context,
                        'تمت إضافة ${product.name} مع الإضافات للسلة بنجاح');
                  },
                  child: const Text('أضف للسلة',
                      style: TextStyle(fontWeight: FontWeight.bold)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NetworkStatusBanner extends StatelessWidget {
  const _NetworkStatusBanner();

  @override
  Widget build(BuildContext context) {
    final isConnected =
        context.select<AppState, bool>((s) => s.isConnectedToInternet);
    if (isConnected) return const SizedBox.shrink();

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
      color: Colors.red[800],
      child: const Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.wifi_off, color: Colors.white, size: 16),
          SizedBox(width: 8),
          Text(
            'تم انقطاع الإنترنت',
            style: TextStyle(
                color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
          ),
        ],
      ),
    );
  }
}

class _OrderWarningBanner extends StatelessWidget {
  const _OrderWarningBanner();

  @override
  Widget build(BuildContext context) {
    final isDark = context.select<AppState, bool>((s) => s.isDarkMode);
    final bg = isDark ? Colors.amber : const Color(0xFF0D47A1);
    final fg = isDark ? Colors.black : Colors.white;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
      decoration: BoxDecoration(
        color: bg,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.2),
            blurRadius: 4,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.warning_amber_rounded, color: fg, size: 18),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              'الرجاء عدم إغلاق الإنترنت أو الخروج من التطبيق أثناء الطلب',
              style: TextStyle(
                color: fg,
                fontSize: 11.5,
                fontWeight: FontWeight.bold,
              ),
              textAlign: TextAlign.center,
            ),
          ),
        ],
      ),
    );
  }
}

class _FloatingCartPill extends StatelessWidget {
  final Color accent;
  final bool isDark;
  final String Function(double) formatPrice;
  final VoidCallback onTap;

  const _FloatingCartPill({
    required this.accent,
    required this.isDark,
    required this.formatPrice,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Selector<AppState, (bool, int, double)>(
      selector: (_, s) =>
          (s.cartItems.isNotEmpty, s.totalCartItemsCount, s.totalAmount),
      builder: (context, data, _) {
        final (hasItems, count, total) = data;
        if (!hasItems) return const SizedBox.shrink();

        return Positioned(
          left: 16,
          right: 16,
          bottom: 16,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOutBack,
            child: GestureDetector(
              onTap: onTap,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: isDark
                        ? [Colors.amber.shade800, Colors.amber.shade600]
                        : [const Color(0xFF0D47A1), const Color(0xFF1976D2)],
                    begin: Alignment.centerLeft,
                    end: Alignment.centerRight,
                  ),
                  borderRadius: BorderRadius.circular(30),
                  boxShadow: [
                    BoxShadow(
                      color: accent.withOpacity(0.4),
                      blurRadius: 15,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: isDark ? Colors.black : Colors.white,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(Icons.shopping_bag_outlined,
                          color: accent, size: 20),
                    ),
                    const SizedBox(width: 12),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '$count منتجات بالسلة',
                          style: TextStyle(
                            color: isDark ? Colors.black : Colors.white,
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                          ),
                        ),
                        Text(
                          '${formatPrice(total)} ر.ي',
                          style: TextStyle(
                            color: isDark ? Colors.black87 : Colors.white70,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                    const Spacer(),
                    Text(
                      'إتمام الطلب',
                      style: TextStyle(
                        color: isDark ? Colors.black : Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 14,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(Icons.arrow_forward_ios,
                        color: isDark ? Colors.black : Colors.white, size: 14),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ShopTabView extends StatelessWidget {
  final _HomeScreenState state;
  final Color cardBg;
  final Color textColor;
  final Color accent;
  final bool isDark;

  const _ShopTabView({
    required this.state,
    required this.cardBg,
    required this.textColor,
    required this.accent,
    required this.isDark,
  });

  @override
  Widget build(BuildContext context) {
    final appState = Provider.of<AppState>(context, listen: false);
    final isStoreOpen =
        context.select<AppState, bool>((s) => state._isEffectiveStoreOpen(s));
    final startHour = context.select<AppState, int>((s) => s.startHour);
    final endHour = context.select<AppState, int>((s) => s.endHour);
    final products =
        context.select<AppState, List<ProductModel>>((s) => s.products);
    final restaurantsList = context
        .select<AppState, List<Map<String, dynamic>>>((s) => s.restaurantsList);
    final homeProjectsList = context.select<AppState, List<Map<String, dynamic>>>(
        (s) => s.homeProjectsList);
    final userId =
        context.select<AppState, String>((s) => s.userProfile?['id'] ?? 'guest');

    if (state.selectedCategory == 'طلبات أخرى') {
      return Padding(
        padding: const EdgeInsets.all(12.0),
        child: ListView(
          controller: state._otherOrdersScrollController,
          physics: const BouncingScrollPhysics(),
          children: [
            _buildStoreHoursStatusBar(isStoreOpen, startHour, endHour),
            _buildWasalliAndOtherOrdersRow(context, appState, userId),
            _buildCategoriesHorizontalList(),
            _buildBreadcrumbBar(),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: cardBg,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: accent.withOpacity(0.35)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('طلب خاص أو خدمة أخرى',
                      style: TextStyle(
                          color: accent,
                          fontWeight: FontWeight.bold,
                          fontSize: 14)),
                  const SizedBox(height: 10),
                  TextField(
                    controller: state._customItemNameController,
                    style: TextStyle(color: textColor),
                    decoration: const InputDecoration(
                        labelText: 'تفاصيل الطلب', isDense: true),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: state._customItemPriceController,
                    keyboardType: TextInputType.number,
                    style: TextStyle(color: textColor),
                    decoration: const InputDecoration(
                        labelText: 'السعر التقديري (ر.ي)', isDense: true),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: state._customItemNotesController,
                    style: TextStyle(color: textColor),
                    maxLines: 2,
                    decoration: const InputDecoration(
                        labelText: 'وصف الطلب للمندوب (اختياري)',
                        isDense: true),
                  ),
                  const SizedBox(height: 12),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                        backgroundColor: accent,
                        minimumSize: const Size(double.infinity, 44),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10))),
                    onPressed: () {
                      final nameText =
                          state._customItemNameController.text.trim();
                      final priceText =
                          state._customItemPriceController.text.trim();
                      final parsedPrice = double.tryParse(priceText);
                      if (nameText.isEmpty) {
                        state._showCleanSnackBar(
                            context, 'الرجاء إدخال تفاصيل الطلب');
                        return;
                      }
                      if (parsedPrice == null || parsedPrice <= 0) {
                        state._showCleanSnackBar(context,
                            'الرجاء إدخال سعر تقديري صحيح أكبر من صفر');
                        return;
                      }
                      final notesText =
                          state._customItemNotesController.text.trim();
                      final combinedName = notesText.isNotEmpty
                          ? '$nameText — ملاحظة للمندوب: $notesText'
                          : nameText;
                      appState.addCustomOrderToCart(
                          customName: combinedName,
                          estimatedPrice: parsedPrice);
                      state._customItemNameController.clear();
                      state._customItemPriceController.clear();
                      state._customItemNotesController.clear();
                      FocusScope.of(context).unfocus();
                      state._showCleanSnackBar(
                          context, 'تمت إضافة الطلب الخاص للسلة');
                    },
                    child: Text('إضافة للسلة',
                        style: TextStyle(
                            color: isDark ? Colors.black : Colors.white,
                            fontWeight: FontWeight.bold)),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    final searchQuery = state._debouncedSearchQuery;
    final bool hasActiveSearch = searchQuery.isNotEmpty;
    final bool isPharmacyDirect =
        state._isPharmacyCategory(state.selectedCategory) && !hasActiveSearch;

    List<ProductModel> filteredProducts = [];
    final bool isCategoryWithShops = state.selectedCategory == 'المطاعم' ||
        state.selectedCategory == 'حلويات ومعجنات' ||
        state._isGiftCategory(state.selectedCategory) ||
        state.selectedCategory == 'البقالات' ||
        state._isHomeProjectCategory(state.selectedCategory);

    if (isPharmacyDirect) {
      filteredProducts = const [];
    } else if (isCategoryWithShops && state.selectedRestaurantName != null) {
      filteredProducts = products.where((p) {
        final pCat = p.category.trim().toLowerCase();
        final sCat = state.selectedCategory.trim().toLowerCase();
        final matchesCategory = state.selectedCategory == 'الكل' ||
            pCat == sCat ||
            (state._isHomeProjectCategory(sCat) &&
                state._isHomeProjectCategory(pCat)) ||
            (state._isGiftCategory(sCat) && state._isGiftCategory(pCat));
        final matchesRestaurant = p.restaurantName.trim().toLowerCase() ==
            state.selectedRestaurantName!.trim().toLowerCase();
        final matchesSubCategory = state.selectedStoreSubCategory == 'الكل' ||
            p.subCategory.trim().toLowerCase() ==
                state.selectedStoreSubCategory.trim().toLowerCase();
        final matchesSearch = state._matchesProductSearch(p, searchQuery);
        return matchesCategory &&
            matchesRestaurant &&
            matchesSubCategory &&
            matchesSearch;
      }).toList();
    } else if (!isCategoryWithShops ||
        state.selectedCategory == 'الكل' ||
        hasActiveSearch) {
      filteredProducts = products.where((p) {
        if (state._isPharmacyCategory(p.category) && !hasActiveSearch) {
          return false;
        }
        final matchesCategory = state.selectedCategory == 'الكل' ||
            hasActiveSearch ||
            p.category.trim().toLowerCase() ==
                state.selectedCategory.trim().toLowerCase() ||
            (state._isProduceCategory(state.selectedCategory) &&
                state._isProduceCategory(p.category));
        final matchesSearch = state._matchesProductSearch(p, searchQuery);
        return matchesCategory && matchesSearch;
      }).toList();
    }

    // شبكة المنتجات تُعرض كـ Sliver كسول (تُبنى العناصر الظاهرة فقط) بدل
    // GridView(shrinkWrap) الذي كان يبني كل المنتجات دفعة واحدة.
    final bool showProductsSliverGrid =
        !(state._isInitialFetching && products.isEmpty) &&
            !isPharmacyDirect &&
            !(isCategoryWithShops &&
                state.selectedRestaurantName == null &&
                !hasActiveSearch) &&
            filteredProducts.isNotEmpty;

    return RefreshIndicator(
      color: accent,
      onRefresh: () async {
        state.setState(() {
          state._promoBannersFuture = state._fetchActivePromoBanners();
        });
        await Future.wait([
          appState.fetchStoreSettings(),
          appState.fetchRestaurantsAndCategories(),
          appState.fetchProductsFromSupabase(),
          state._fetchCustomerRatingsSummaries(),
        ]);
      },
      child: CustomScrollView(
        controller: state._shopScrollController,
        cacheExtent: 650,
        physics: const AlwaysScrollableScrollPhysics(
          parent: BouncingScrollPhysics(),
        ),
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
            sliver: SliverList(
              delegate: SliverChildListDelegate(
                <Widget>[
          _buildStoreHoursStatusBar(isStoreOpen, startHour, endHour),
          _buildIntegratedSearchBar(appState),
          _buildDynamicPromoBanners(),
          _buildWasalliAndOtherOrdersRow(context, appState, userId),
          _buildAdBannerWidget(),
          _buildCategoriesHorizontalList(),
          _buildBreadcrumbBar(),
          if (state._isInitialFetching && products.isEmpty) ...[
            _buildLoadingGridSkeleton(),
          ] else if (isPharmacyDirect) ...[
            _buildGiftOrPharmacyOrderForm(context, appState),
          ] else if (isCategoryWithShops &&
              state.selectedRestaurantName == null &&
              !hasActiveSearch) ...[
            if (state._isGroceryCategory(state.selectedCategory))
              _buildGiftOrPharmacyOrderForm(context, appState),
            _buildStoresGridSection(
                appState, products, restaurantsList, homeProjectsList),
          ] else ...[
            if (isCategoryWithShops && state.selectedRestaurantName != null) ...[
              _buildSelectedStoreHeader(appState),
              if (state._supportsLaterPricedFreeForm(state.selectedCategory))
                _buildGiftOrPharmacyOrderForm(context, appState),
              _buildStoreSubCategoriesBar(appState),
            ],
            if ((state._isProduceCategory(state.selectedCategory) ||
                    state._isGroceryCategory(state.selectedCategory)) &&
                state.selectedRestaurantName == null &&
                !hasActiveSearch)
              _buildGiftOrPharmacyOrderForm(context, appState),
            if (filteredProducts.isEmpty &&
                !state._supportsLaterPricedFreeForm(state.selectedCategory))
              const Padding(
                padding: EdgeInsets.all(24.0),
                child: Center(
                    child: Text('لا توجد منتجات مطابقة',
                        style: TextStyle(color: Colors.grey, fontSize: 13))),
              )
            ,
          ],
                ],
                addAutomaticKeepAlives: false,
              ),
            ),
          ),
          if (showProductsSliverGrid)
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              sliver: _buildProductsGrid(context, appState, filteredProducts),
            ),
          const SliverToBoxAdapter(child: SizedBox(height: 68)),
        ],
      ),
    );
  }

  Widget _buildStoreHoursStatusBar(bool isOpen, int startHour, int endHour) {
    final String hoursText =
        '${state._formatHourLabel(startHour)} - ${state._formatHourLabel(endHour)}';
    final Color statusColor = isOpen ? Colors.green : Colors.redAccent;
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: statusColor.withOpacity(0.45)),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: statusColor,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                isOpen ? 'مفتوح الآن' : 'مغلق حالياً',
                style: TextStyle(
                  color: statusColor,
                  fontWeight: FontWeight.bold,
                  fontSize: 12.5,
                ),
              ),
            ],
          ),
          Text(
            'ساعات العمل: $hoursText',
            style: TextStyle(
              color: textColor.withOpacity(0.8),
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDynamicPromoBanners() {
    return FutureBuilder<List<dynamic>>(
      future: state._promoBannersFuture,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return const SizedBox.shrink();
        }
        if (!snapshot.hasData || (snapshot.data ?? []).isEmpty) {
          return const SizedBox.shrink();
        }
        final banners = snapshot.data!;
        return SizedBox(
          height: 98,
          child: PageView.builder(
            controller: state._promoPageController,
            physics: const BouncingScrollPhysics(),
            itemCount: banners.length,
            itemBuilder: (context, index) {
              final banner = banners[index];
              return Container(
                margin: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: isDark
                        ? [
                            Colors.amber.shade800,
                            Colors.amber.shade600,
                            Colors.orangeAccent
                          ]
                        : [
                            const Color(0xFF0D47A1),
                            const Color(0xFF1565C0),
                            const Color(0xFF1E88E5)
                          ],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            banner['title'] ?? '',
                            style: TextStyle(
                              color: isDark ? Colors.black : Colors.white,
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            banner['subtitle'] ?? '',
                            style: TextStyle(
                              color: isDark ? Colors.black87 : Colors.white70,
                              fontSize: 11,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    Icon(Icons.local_offer,
                        color: isDark ? Colors.black87 : Colors.white,
                        size: 28),
                  ],
                ),
              );
            },
          ),
        );
      },
    );
  }

  Widget _buildAdBannerWidget() {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: accent.withOpacity(0.35), width: 1),
      ),
      child: Row(
        children: [
          Icon(Icons.campaign_rounded, color: accent, size: 26),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'مساحتك الإعلانية هنا',
                  style: TextStyle(
                      color: textColor,
                      fontWeight: FontWeight.bold,
                      fontSize: 13),
                ),
                const SizedBox(height: 2),
                Text(
                  'أعلن معنا واوصل لآلاف العملاء في تعز!',
                  style: TextStyle(
                      color: textColor.withOpacity(0.75), fontSize: 11),
                ),
              ],
            ),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: accent,
              foregroundColor: isDark ? Colors.black : Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              minimumSize: Size.zero,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8)),
            ),
            onPressed: () => state._launchWhatsAppForAd(),
            child: const Text('احجز',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  Widget _buildWasalliAndOtherOrdersRow(
      BuildContext context, AppState appState, String token) {
    final isOtherSelected = state.selectedCategory == 'طلبات أخرى';
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
      child: Row(
        children: [
          Expanded(
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () {
                  HapticFeedback.selectionClick();
                  Navigator.push(
                    context,
                    PageRouteBuilder(
                      pageBuilder: (context, animation, secondaryAnimation) =>
                          CustomDeliveryScreen(token: token),
                      transitionsBuilder:
                          (context, animation, secondaryAnimation, child) {
                        return FadeTransition(opacity: animation, child: child);
                      },
                    ),
                  );
                },
                child: Ink(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: isDark
                          ? [const Color(0xFF332700), const Color(0xFF1E1E1E)]
                          : [const Color(0xFFE3F2FD), Colors.white],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: accent, width: 1.2),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.delivery_dining, color: accent, size: 24),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'خدمة وصل لي',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: isDark ? Colors.white : Colors.black87,
                                fontSize: 12.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              'توصيل خاص مرن',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: isDark ? Colors.grey : Colors.black54,
                                fontSize: 10.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Icon(Icons.arrow_forward_ios, color: accent, size: 13),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () {
                  HapticFeedback.selectionClick();
                  state.setState(() {
                    state.selectedCategory =
                        isOtherSelected ? 'الكل' : 'طلبات أخرى';
                    state.selectedRestaurantName = null;
                    state.selectedStoreSubCategory = 'الكل';
                    state._clearSearchState();
                  });
                  state.scrollHomeToTop(animated: true);
                },
                child: Ink(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: isOtherSelected
                          ? [accent.withOpacity(0.28), accent.withOpacity(0.12)]
                          : (isDark
                              ? [
                                  const Color(0xFF262626),
                                  const Color(0xFF1E1E1E)
                                ]
                              : [const Color(0xFFF3F6FA), Colors.white]),
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: accent.withOpacity(isOtherSelected ? 1.0 : 0.7),
                      width: isOtherSelected ? 1.6 : 1.1,
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.playlist_add_check_circle_rounded,
                          color: accent, size: 24),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'طلبات أخرى',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: isDark ? Colors.white : Colors.black87,
                                fontSize: 12.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              'طلب خاص أو خدمة',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: isDark ? Colors.grey : Colors.black54,
                                fontSize: 10.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Icon(
                        isOtherSelected
                            ? Icons.keyboard_arrow_up
                            : Icons.arrow_forward_ios,
                        color: accent,
                        size: 13,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCategoriesHorizontalList() {
    const categoriesList = _HomeScreenState._categoriesConfig;

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
      decoration: BoxDecoration(
        color: cardBg.withOpacity(0.55),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.grey.withOpacity(0.18)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 4, bottom: 6),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'الأقسام',
                  style: TextStyle(
                    color: accent,
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                  ),
                ),
                Text(
                  'اسحب للتصفح ◀',
                  style: TextStyle(
                    color: textColor.withOpacity(0.5),
                    fontSize: 10.5,
                  ),
                ),
              ],
            ),
          ),
          SizedBox(
            height: 78,
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              physics: const BouncingScrollPhysics(),
              itemCount: categoriesList.length,
              itemBuilder: (context, index) {
                final catItem = categoriesList[index];
                final catName = catItem['category'] as String;
                final isSelected = state.selectedCategory == catName;
                return GestureDetector(
                  onTap: () {
                    HapticFeedback.selectionClick();
                    state.setState(() {
                      state.selectedCategory = catName;
                      state.selectedRestaurantName = null;
                      state.selectedStoreSubCategory = 'الكل';
                      state._clearSearchState();
                    });
                    state.scrollHomeToTop(animated: true);
                  },
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    width: 82,
                    margin: const EdgeInsets.symmetric(horizontal: 4),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                    decoration: BoxDecoration(
                      color: isSelected ? accent.withOpacity(0.18) : cardBg,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color:
                            isSelected ? accent : Colors.grey.withOpacity(0.25),
                        width: isSelected ? 1.6 : 1,
                      ),
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: CachedNetworkImage(
                            imageUrl: catItem['image'] as String,
                            width: 34,
                            height: 34,
                            fit: BoxFit.cover,
                            memCacheWidth: 120,
                            memCacheHeight: 120,
                            errorWidget: (context, url, error) => Icon(
                              Icons.category_rounded,
                              color: accent,
                              size: 24,
                            ),
                          ),
                        ),
                        const SizedBox(height: 5),
                        Text(
                          catItem['title'] as String,
                          textAlign: TextAlign.center,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: isSelected ? accent : textColor,
                            fontWeight:
                                isSelected ? FontWeight.bold : FontWeight.w600,
                            fontSize: 11,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBreadcrumbBar() {
    if (state.selectedCategory == 'الكل' &&
        state.selectedRestaurantName == null) {
      return const SizedBox.shrink();
    }
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: accent.withOpacity(0.25)),
      ),
      child: Row(
        children: [
          InkWell(
            onTap: () {
              HapticFeedback.selectionClick();
              state.setState(() {
                if (state.selectedRestaurantName != null) {
                  state.selectedRestaurantName = null;
                  state.selectedStoreSubCategory = 'الكل';
                } else {
                  state.selectedCategory = 'الكل';
                  state.selectedStoreSubCategory = 'الكل';
                }
              });
              state.scrollHomeToTop(animated: true);
            },
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.arrow_back_ios_new_rounded,
                      size: 13, color: accent),
                  const SizedBox(width: 4),
                  Text(
                    'رجوع',
                    style: TextStyle(
                        color: accent,
                        fontSize: 12,
                        fontWeight: FontWeight.bold),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          Container(width: 1, height: 14, color: Colors.grey.withOpacity(0.3)),
          const SizedBox(width: 8),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  InkWell(
                    onTap: () => state._resetToHomeView(
                        clearSearch: false, animateScroll: true),
                    child: Text(
                      'الرئيسية',
                      style: TextStyle(
                          color: textColor.withOpacity(0.7), fontSize: 11.5),
                    ),
                  ),
                  if (state.selectedCategory != 'الكل') ...[
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: Icon(Icons.chevron_left_rounded,
                          size: 15, color: Colors.grey.withOpacity(0.7)),
                    ),
                    InkWell(
                      onTap: state.selectedRestaurantName != null
                          ? () {
                              state.setState(() {
                                state.selectedRestaurantName = null;
                                state.selectedStoreSubCategory = 'الكل';
                              });
                            }
                          : null,
                      child: Text(
                        state.selectedCategory,
                        style: TextStyle(
                          color: state.selectedRestaurantName == null
                              ? accent
                              : textColor.withOpacity(0.8),
                          fontWeight: state.selectedRestaurantName == null
                              ? FontWeight.bold
                              : FontWeight.normal,
                          fontSize: 11.5,
                        ),
                      ),
                    ),
                  ],
                  if (state.selectedRestaurantName != null) ...[
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: Icon(Icons.chevron_left_rounded,
                          size: 15, color: Colors.grey.withOpacity(0.7)),
                    ),
                    Text(
                      state.selectedRestaurantName!,
                      style: TextStyle(
                          color: accent,
                          fontWeight: FontWeight.bold,
                          fontSize: 11.5),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildIntegratedSearchBar(AppState appState) {
    final matchingStores =
        state._findMatchingStores(appState, state._debouncedSearchQuery);
    const searchScopes = [
      {'key': 'all', 'label': 'الكل', 'icon': Icons.all_inclusive},
      {'key': 'products', 'label': 'المنتجات', 'icon': Icons.fastfood},
      {'key': 'stores', 'label': 'المتاجر', 'icon': Icons.storefront},
      {
        'key': 'subCategories',
        'label': 'الأقسام الداخلية',
        'icon': Icons.category
      },
    ];
    return AnimatedContainer(
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
      margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      padding: EdgeInsets.symmetric(
        horizontal: 10,
        vertical: state._isSearching || state._searchController.text.isNotEmpty
            ? 10
            : 6,
      ),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: (state._isSearching || state._searchController.text.isNotEmpty)
              ? accent.withOpacity(0.55)
              : Colors.grey.withOpacity(0.22),
          width: (state._isSearching || state._searchController.text.isNotEmpty)
              ? 1.3
              : 1.0,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.08),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: state._searchController,
                  focusNode: state._searchFocusNode,
                  style: TextStyle(color: textColor, fontSize: 13),
                  onTap: () {
                    if (!state._isSearching) {
                      state.setState(() => state._isSearching = true);
                    }
                  },
                  decoration: InputDecoration(
                    hintText: state._searchHintText(),
                    hintStyle:
                        const TextStyle(color: Colors.grey, fontSize: 12),
                    prefixIcon:
                        Icon(Icons.search_rounded, color: accent, size: 20),
                    suffixIcon: state._searchController.text.isNotEmpty
                        ? IconButton(
                            icon: Icon(Icons.close_rounded,
                                color: accent, size: 19),
                            onPressed: () {
                              state.setState(() {
                                state._clearSearchState();
                              });
                            },
                          )
                        : null,
                    filled: true,
                    fillColor:
                        isDark ? const Color(0xFF121212) : Colors.grey[100],
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 9),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide.none,
                    ),
                  ),
                  onChanged: state._onSearchTextChanged,
                ),
              ),
              if (state._isSearching ||
                  state._searchController.text.isNotEmpty) ...[
                const SizedBox(width: 4),
                IconButton(
                  tooltip: 'طي خيارات البحث',
                  onPressed: () {
                    FocusManager.instance.primaryFocus?.unfocus();
                    state.setState(() {
                      state._isSearching = false;
                      state._clearSearchState();
                      state._searchScope = 'all';
                    });
                  },
                  icon: const Icon(Icons.keyboard_arrow_up_rounded,
                      color: Colors.grey),
                ),
              ],
            ],
          ),
          AnimatedCrossFade(
            duration: const Duration(milliseconds: 220),
            crossFadeState:
                (state._isSearching || state._searchController.text.isNotEmpty)
                    ? CrossFadeState.showSecond
                    : CrossFadeState.showFirst,
            firstChild: const SizedBox.shrink(),
            secondChild: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: 8),
                SizedBox(
                  height: 32,
                  child: ListView.builder(
                    scrollDirection: Axis.horizontal,
                    physics: const BouncingScrollPhysics(),
                    itemCount: searchScopes.length,
                    itemBuilder: (context, index) {
                      final item = searchScopes[index];
                      final key = item['key'] as String;
                      final label = item['label'] as String;
                      final icon = item['icon'] as IconData;
                      final isSelected = state._searchScope == key;
                      return Padding(
                        padding: const EdgeInsets.only(left: 6),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () {
                            HapticFeedback.selectionClick();
                            state.setState(() => state._searchScope = key);
                          },
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 180),
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            decoration: BoxDecoration(
                              color: isSelected
                                  ? accent
                                  : (isDark
                                      ? const Color(0xFF121212)
                                      : Colors.grey[100]),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: isSelected
                                    ? accent
                                    : Colors.grey.withOpacity(0.25),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  icon,
                                  size: 14,
                                  color: isSelected
                                      ? (isDark ? Colors.black : Colors.white)
                                      : accent,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  label,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: isSelected
                                        ? (isDark ? Colors.black : Colors.white)
                                        : textColor,
                                    fontWeight: isSelected
                                        ? FontWeight.bold
                                        : FontWeight.normal,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
                if (matchingStores.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    'متاجر مطابقة:',
                    style: TextStyle(
                        color: accent,
                        fontSize: 11,
                        fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: matchingStores.map((st) {
                      final sName = st['name'] ?? '';
                      final sCat = st['category'] ??
                          state._resolveStoreCategory(appState, sName);
                      return ActionChip(
                        avatar: Icon(Icons.storefront, size: 15, color: accent),
                        label: Text(sName, style: const TextStyle(fontSize: 11)),
                        backgroundColor:
                            isDark ? const Color(0xFF121212) : Colors.grey[100],
                        side: BorderSide(color: accent.withOpacity(0.35)),
                        onPressed: () {
                          HapticFeedback.selectionClick();
                          state.setState(() {
                            state.selectedCategory = sCat;
                            state.selectedRestaurantName = sName;
                            state.selectedStoreSubCategory = 'الكل';
                            state._clearSearchState();
                            state._isSearching = false;
                          });
                          state.scrollHomeToTop(animated: true);
                        },
                      );
                    }).toList(),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLoadingGridSkeleton() {
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        childAspectRatio: 0.85,
        crossAxisSpacing: 10,
        mainAxisSpacing: 10,
      ),
      itemCount: 4,
      itemBuilder: (context, index) {
        return Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: cardBg,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: accent.withOpacity(0.15)),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(
                  strokeWidth: 2.2,
                  color: accent.withOpacity(0.6),
                ),
              ),
              const SizedBox(height: 12),
              Container(
                height: 10,
                width: 80,
                decoration: BoxDecoration(
                  color: Colors.grey.withOpacity(0.2),
                  borderRadius: BorderRadius.circular(6),
                ),
              ),
              const SizedBox(height: 6),
              Container(
                height: 8,
                width: 55,
                decoration: BoxDecoration(
                  color: Colors.grey.withOpacity(0.15),
                  borderRadius: BorderRadius.circular(6),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildGiftOrPharmacyOrderForm(
      BuildContext context, AppState appState) {
    final isPharmacy = state._isPharmacyCategory(state.selectedCategory);
    final isGrocery = state._isGroceryCategory(state.selectedCategory);
    final isProduce = state._isProduceCategory(state.selectedCategory);
    final sectionLabel = isPharmacy
        ? 'قسم الصيدلية'
        : (isGrocery
            ? 'قسم البقالات'
            : (isProduce ? 'الخضار والفواكه' : 'هدايا واكسسوارات'));

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: accent.withOpacity(0.45), width: 1.2),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.1),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                isPharmacy
                    ? Icons.local_pharmacy
                    : (isGrocery
                        ? Icons.local_grocery_store
                        : (isProduce ? Icons.eco : Icons.card_giftcard)),
                color: accent,
                size: 22,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  state.selectedRestaurantName != null
                      ? 'طلب من متجر: ${state.selectedRestaurantName}'
                      : 'إدخال أصناف — $sectionLabel',
                  style: TextStyle(
                    color: accent,
                    fontWeight: FontWeight.bold,
                    fontSize: 14.5,
                  ),
                ),
              ),
              if (state.selectedRestaurantName != null)
                TextButton.icon(
                  onPressed: () {
                    state.setState(() {
                      state.selectedRestaurantName = null;
                    });
                  },
                  icon: Icon(Icons.swap_horiz, size: 16, color: accent),
                  label: Text('تغيير المتجر',
                      style: TextStyle(color: accent, fontSize: 12)),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'أدخل الأصناف بالترتيب حبة بحبة مع وصف أو توضيح لكل صنف — السعر يحدد لاحقاً من المندوب:',
            style: TextStyle(color: textColor.withOpacity(0.75), fontSize: 12),
          ),
          const SizedBox(height: 12),
          ...List.generate(state._multiItemEntries.length, (index) {
            final entry = state._multiItemEntries[index];
            final int sequenceNumber = index + 1;
            return Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: isDark ? const Color(0xFF161616) : Colors.grey[50],
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: accent.withOpacity(0.25)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 2),
                            decoration: BoxDecoration(
                              color: accent.withOpacity(0.15),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              '$sequenceNumber-',
                              style: TextStyle(
                                color: accent,
                                fontWeight: FontWeight.bold,
                                fontSize: 12.5,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            'صنف رقم $sequenceNumber',
                            style: TextStyle(
                              color: accent,
                              fontWeight: FontWeight.bold,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                      if (state._multiItemEntries.length > 1)
                        InkWell(
                          onTap: () => state._removeMultiItemRow(index),
                          borderRadius: BorderRadius.circular(8),
                          child: const Padding(
                            padding: EdgeInsets.symmetric(
                                horizontal: 6, vertical: 2),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.delete_outline,
                                    size: 16, color: Colors.redAccent),
                                SizedBox(width: 2),
                                Text(
                                  'حذف الصنف',
                                  style: TextStyle(
                                      color: Colors.redAccent,
                                      fontSize: 11,
                                      fontWeight: FontWeight.bold),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: entry.nameController,
                    textInputAction: TextInputAction.next,
                    style: TextStyle(color: textColor),
                    decoration: InputDecoration(
                      labelText: 'اسم الصنف رقم ($sequenceNumber)*',
                      hintText: isPharmacy
                          ? 'مثال: دواء خافض حرارة / فيتامينات'
                          : (isGrocery
                              ? 'مثال: سكر / أرز / حليب / معلبات / منظفات'
                              : (isProduce
                                  ? 'مثال: طماطم / بطاطس / كزبرة / موز'
                                  : 'مثال: باقة ورد / هدية / إكسسوار')),
                      prefixIcon:
                          Icon(Icons.shopping_bag_outlined, color: accent),
                      filled: true,
                      fillColor:
                          isDark ? const Color(0xFF121212) : Colors.grey[100],
                      border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12)),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: entry.detailsController,
                    style: TextStyle(color: textColor),
                    maxLines: 2,
                    decoration: InputDecoration(
                      labelText:
                          'وصف وتوضيح الصنف رقم ($sequenceNumber) للمندوب (اختياري)',
                      hintText: isPharmacy
                          ? 'الجرعة أو التركيز أو الكمية (اختياري)...'
                          : (isGrocery
                              ? 'الكمية أو الحجم أو الماركة (اختياري)...'
                              : (isProduce
                                  ? 'الوزن بالكيلو أو طازج/وسط (اختياري)...'
                                  : 'أي توضيح أو ملاحظة للمندوب (اختياري)...')),
                      prefixIcon:
                          Icon(Icons.description_outlined, color: accent),
                      filled: true,
                      fillColor:
                          isDark ? const Color(0xFF121212) : Colors.grey[100],
                      border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12)),
                      isDense: true,
                    ),
                  ),
                ],
              ),
            );
          }),
          Align(
            alignment: Alignment.centerRight,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: accent,
                side: BorderSide(color: accent),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10)),
              ),
              onPressed: state._addMultiItemRow,
              icon: const Icon(Icons.add_circle_outline, size: 18),
              label: const Text(
                'إضافة صنف آخر بالترتيب',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5),
              ),
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            height: 46,
            child: ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: accent,
                foregroundColor: isDark ? Colors.black : Colors.white,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
              ),
              onPressed: () {
                final List<Map<String, dynamic>> orderedItems = [];
                for (int i = 0; i < state._multiItemEntries.length; i++) {
                  final entry = state._multiItemEntries[i];
                  final name = entry.nameController.text.trim();
                  final details = entry.detailsController.text.trim();
                  if (name.isNotEmpty) {
                    orderedItems.add({
                      'seq': orderedItems.length + 1,
                      'name': name,
                      'details': details,
                    });
                  }
                }
                if (orderedItems.isEmpty) {
                  state._showCleanSnackBar(
                      context, 'الرجاء إدخال اسم صنف واحد على الأقل');
                  return;
                }
                final String targetStoreName =
                    state.selectedRestaurantName ?? sectionLabel;
                final storePrefix = '[$targetStoreName] ';

                for (final item in orderedItems) {
                  final int seq = item['seq'] as int;
                  final String itemName = item['name'] as String;
                  final String itemDetails = item['details'] as String;
                  final combinedCustomName = itemDetails.isNotEmpty
                      ? '$storePrefix$seq- $itemName — الوصف: $itemDetails (السعر يحدد لاحقاً من المندوب)'
                      : '$storePrefix$seq- $itemName (السعر يحدد لاحقاً من المندوب)';
                  appState.addCustomOrderToCart(
                    customName: combinedCustomName,
                    estimatedPrice: 0.0,
                    isVariablePrice: true,
                  );
                }
                state._resetMultiItemRows();
                FocusScope.of(context).unfocus();
                HapticFeedback.lightImpact();
                state._showCleanSnackBar(
                  context,
                  orderedItems.length == 1
                      ? 'تمت إضافة الصنف للسلة (السعر يحدد لاحقاً من المندوب)'
                      : 'تمت إضافة ${orderedItems.length} أصناف بالترتيب للسلة (السعر يحدد لاحقاً من المندوب)',
                  duration: const Duration(seconds: 3),
                  action: SnackBarAction(
                    label: 'عرض السلة',
                    textColor: isDark ? Colors.amber : Colors.lightBlueAccent,
                    onPressed: () {
                      if (!context.mounted) return;
                      if (appState.userProfile == null) {
                        Navigator.push(
                          context,
                          PageRouteBuilder(
                            pageBuilder:
                                (context, animation, secondaryAnimation) =>
                                    PhoneAuthScreen(
                              onLoginSuccess: () {
                                Navigator.pop(context);
                                state.setState(() => state._currentIndex = 1);
                              },
                            ),
                            transitionsBuilder: (context, animation,
                                secondaryAnimation, child) {
                              return FadeTransition(
                                  opacity: animation, child: child);
                            },
                          ),
                        );
                        return;
                      }
                      state.setState(() => state._currentIndex = 1);
                    },
                  ),
                );
              },
              icon: const Icon(Icons.add_shopping_cart),
              label: const Text(
                'إضافة الأصناف للسلة',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStoresGridSection(
    AppState appState,
    List<ProductModel> products,
    List<Map<String, dynamic>> restaurantsList,
    List<Map<String, dynamic>> homeProjectsList,
  ) {
    final targetCat = state.selectedCategory.trim().toLowerCase();
    final isHomeProjCat = state._isHomeProjectCategory(targetCat);
    final isGiftCat = state._isGiftCategory(targetCat);

    bool matchesTargetCategory(String rawCat) {
      final c = rawCat.trim().toLowerCase();
      if (isHomeProjCat) return state._isHomeProjectCategory(c);
      if (isGiftCat) return state._isGiftCategory(c);
      return c == targetCat;
    }

    final List<Map<String, dynamic>> dbStores = [];
    final Map<String, int> nameToIndex = {};
    void addOrEnrichStore(Map<String, dynamic> rawStore) {
      final isActive = rawStore['is_active'] ?? true;
      if (isActive == false) return;
      final name = (rawStore['name'] ?? '').toString().trim();
      if (name.isEmpty) return;
      final key = name.toLowerCase();
      final incomingLogo =
          (rawStore['logo_url'] ?? rawStore['image_url'] ?? '')
              .toString()
              .trim();
      if (!nameToIndex.containsKey(key)) {
        nameToIndex[key] = dbStores.length;
        dbStores.add({
          ...rawStore,
          'name': name,
          'logo_url': incomingLogo,
        });
      } else {
        final idx = nameToIndex[key]!;
        final existingLogo =
            (dbStores[idx]['logo_url'] ?? '').toString().trim();
        if (existingLogo.isEmpty && incomingLogo.isNotEmpty) {
          dbStores[idx]['logo_url'] = incomingLogo;
        }
      }
    }

    for (final r in restaurantsList) {
      final rCat = (r['category'] ?? r['type'] ?? '').toString();
      if (matchesTargetCategory(rCat)) {
        addOrEnrichStore(Map<String, dynamic>.from(r));
      }
    }
    if (isHomeProjCat) {
      for (final hp in homeProjectsList) {
        addOrEnrichStore(Map<String, dynamic>.from(hp));
      }
    }
    for (final p in products) {
      if (matchesTargetCategory(p.category) &&
          p.restaurantName.trim().isNotEmpty) {
        addOrEnrichStore({
          'name': p.restaurantName.trim(),
          'logo_url': '',
        });
      }
    }
    if (isGiftCat) {
      for (final defaultGiftStore in _HomeScreenState._defaultGiftStores) {
        addOrEnrichStore({
          'name': defaultGiftStore,
          'logo_url': '',
        });
      }
    }

    if (dbStores.isEmpty) {
      return state._isGroceryCategory(state.selectedCategory)
          ? const SizedBox.shrink()
          : const Padding(
              padding: EdgeInsets.all(18.0),
              child: Center(
                  child: Text('لا توجد متاجر متاحة حالياً',
                      style: TextStyle(color: Colors.grey, fontSize: 12))),
            );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          child: Row(
            children: [
              Icon(
                isGiftCat
                    ? Icons.card_giftcard
                    : (isHomeProjCat ? Icons.home_work : Icons.storefront),
                color: accent,
                size: 18,
              ),
              const SizedBox(width: 6),
              Text(
                isGiftCat
                    ? 'اختر متجر الهدايا والإكسسوارات'
                    : (isHomeProjCat
                        ? 'اختر مشروعاً منزلياً'
                        : 'اختر متجراً'),
                style: TextStyle(
                    color: accent, fontWeight: FontWeight.bold, fontSize: 14),
              ),
            ],
          ),
        ),
        GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.symmetric(horizontal: 6),
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 2,
            childAspectRatio: 1.25,
            crossAxisSpacing: 10,
            mainAxisSpacing: 10,
          ),
          itemCount: dbStores.length,
          itemBuilder: (context, index) {
            final store = dbStores[index];
            final storeName = store['name']?.toString() ?? 'متجر';
            final logoUrl = (store['logo_url'] ?? store['image_url'] ?? '')
                .toString()
                .trim();
            final double? storeRating =
                state._resolveStoreRating(appState, storeName, storeMap: store);
            final bool isStoreOpenNow =
                state._isStoreOpenStatus(store, appState);
            return GestureDetector(
              onTap: () {
                HapticFeedback.selectionClick();
                state.setState(() {
                  state.selectedRestaurantName = storeName;
                  state.selectedStoreSubCategory = 'الكل';
                });
                state.scrollHomeToTop(animated: true);
              },
              child: Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: accent.withOpacity(0.4), width: 1.2),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.1),
                      blurRadius: 6,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
                child: Stack(
                  children: [
                    Positioned(
                      top: 0,
                      right: 0,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: (isStoreOpenNow
                                  ? Colors.green
                                  : Colors.redAccent)
                              .withOpacity(0.14),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          isStoreOpenNow ? 'متاح' : 'مغلق',
                          style: TextStyle(
                            color:
                                isStoreOpenNow ? Colors.green : Colors.redAccent,
                            fontSize: 9.5,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ),
                    Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          CircleAvatar(
                            radius: 24,
                            backgroundColor: accent.withOpacity(0.18),
                            backgroundImage: logoUrl.isNotEmpty
                                ? CachedNetworkImageProvider(logoUrl)
                                : null,
                            onBackgroundImageError:
                                logoUrl.isNotEmpty ? (_, __) {} : null,
                            child: logoUrl.isEmpty
                                ? Icon(
                                    isGiftCat
                                        ? Icons.card_giftcard
                                        : (isHomeProjCat
                                            ? Icons.home_work
                                            : Icons.store),
                                    color: accent,
                                    size: 22)
                                : null,
                          ),
                          const SizedBox(height: 8),
                          Text(
                            storeName,
                            textAlign: TextAlign.center,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                color: textColor,
                                fontWeight: FontWeight.bold,
                                fontSize: 12.5),
                          ),
                          const SizedBox(height: 3),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.star_rounded,
                                  size: 13,
                                  color: isDark
                                      ? Colors.amber
                                      : Colors.amber.shade700),
                              const SizedBox(width: 2),
                              Text(
                                storeRating != null
                                    ? storeRating.toStringAsFixed(1)
                                    : 'جديد',
                                style: TextStyle(
                                    color: textColor.withOpacity(0.85),
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.bold),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _buildSelectedStoreHeader(AppState appState) {
    final double? activeStoreRating =
        state._resolveStoreRating(appState, state.selectedRestaurantName!);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(
                      state._isGiftCategory(state.selectedCategory)
                          ? 'متجر: ${state.selectedRestaurantName}'
                          : 'منتجات: ${state.selectedRestaurantName}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: accent,
                          fontWeight: FontWeight.bold,
                          fontSize: 13.5)),
                ),
                const SizedBox(width: 6),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: accent.withOpacity(0.14),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.star_rounded,
                          size: 13,
                          color:
                              isDark ? Colors.amber : Colors.amber.shade700),
                      const SizedBox(width: 2),
                      Text(
                        activeStoreRating != null
                            ? activeStoreRating.toStringAsFixed(1)
                            : 'جديد',
                        style: TextStyle(
                            color: accent,
                            fontSize: 11,
                            fontWeight: FontWeight.bold),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          TextButton.icon(
            onPressed: () {
              state.setState(() {
                state.selectedRestaurantName = null;
                state.selectedStoreSubCategory = 'الكل';
              });
              state.scrollHomeToTop(animated: true);
            },
            icon: Icon(Icons.swap_horiz, size: 16, color: accent),
            label: Text('تغيير المتجر',
                style: TextStyle(color: accent, fontSize: 12)),
          ),
        ],
      ),
    );
  }

  Widget _buildStoreSubCategoriesBar(AppState appState) {
    final storeSubCategories = appState.getSubCategoriesForStore(
      state.selectedRestaurantName!,
      category: state.selectedCategory,
    );
    if (storeSubCategories.isEmpty) {
      return const SizedBox.shrink();
    }
    final chips = ['الكل', ...storeSubCategories];
    return SizedBox(
      height: 40,
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        physics: const BouncingScrollPhysics(),
        padding: const EdgeInsets.symmetric(horizontal: 6),
        itemCount: chips.length,
        itemBuilder: (context, idx) {
          final sectionName = chips[idx];
          final isSelected = state.selectedStoreSubCategory == sectionName;
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: ChoiceChip(
              label: Text(
                sectionName,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                  color: isSelected
                      ? (isDark ? Colors.black : Colors.white)
                      : textColor,
                ),
              ),
              selected: isSelected,
              selectedColor: accent,
              backgroundColor: cardBg,
              onSelected: (_) {
                HapticFeedback.selectionClick();
                state.setState(() {
                  state.selectedStoreSubCategory = sectionName;
                });
                state.scrollHomeToTop(animated: true);
              },
            ),
          );
        },
      ),
    );
  }

  Widget _buildProductsGrid(
      BuildContext context, AppState appState, List<ProductModel> products) {
    return SliverGrid(
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        childAspectRatio: 0.68,
        crossAxisSpacing: 10,
        mainAxisSpacing: 10,
      ),
      delegate: SliverChildBuilderDelegate(
        (context, index) {
        final ProductModel product = products[index];
        if (!product.available) return const SizedBox.shrink();
        final bool isVariable = state._isManualPriceProduct(product);
        final bool isLaterPriced =
            !isVariable && state._isLaterPricedProduct(product);
        final bool isFav = appState.isProductFavorite(product.id);
        final int qtyInCart = appState.getProductQuantityInCart(product.id);
        final pKey = product.id.trim().toLowerCase();
        final double? pRating = state._productAvgRatings[pKey];
        final int pCount = state._productRatingCounts[pKey] ?? 0;

        return RepaintBoundary(
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: () => state._handleProductTapOrAdd(context, appState, product),
              child: Ink(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: accent.withOpacity(0.35)),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.12),
                      blurRadius: 6,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Stack(
                        children: [
                          Positioned.fill(
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(10),
                              child: product.imageUrl.isNotEmpty
                                  ? CachedNetworkImage(
                                      imageUrl: product.imageUrl,
                                      width: double.infinity,
                                      fit: BoxFit.cover,
                                      memCacheWidth: 260,
                                      memCacheHeight: 260,
                                      placeholder: (context, url) => Center(
                                          child: CircularProgressIndicator(
                                              color: accent, strokeWidth: 2)),
                                      errorWidget: (context, url, error) =>
                                          Container(
                                        color: accent.withOpacity(0.1),
                                        child: Icon(Icons.fastfood,
                                            color: accent, size: 32),
                                      ),
                                    )
                                  : Container(
                                      width: double.infinity,
                                      color: accent.withOpacity(0.15),
                                      child: Icon(Icons.fastfood,
                                          color: accent, size: 32),
                                    ),
                            ),
                          ),
                          Positioned(
                            top: 6,
                            left: 6,
                            child: GestureDetector(
                              onTap: () {
                                HapticFeedback.lightImpact();
                                appState.toggleFavorite(product.id);
                                state._showCleanSnackBar(
                                  context,
                                  !isFav
                                      ? 'تمت إضافة ${product.name} إلى المفضلة'
                                      : 'تمت إزالة ${product.name} من المفضلة',
                                  duration: const Duration(milliseconds: 800),
                                );
                              },
                              child: Container(
                                padding: const EdgeInsets.all(5),
                                decoration: BoxDecoration(
                                  color: Colors.black.withOpacity(0.55),
                                  shape: BoxShape.circle,
                                ),
                                child: Icon(
                                  isFav
                                      ? Icons.favorite
                                      : Icons.favorite_border,
                                  color:
                                      isFav ? Colors.redAccent : Colors.white,
                                  size: 18,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      product.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: textColor,
                          fontWeight: FontWeight.bold,
                          fontSize: 13),
                    ),
                    if (product.description.trim().isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        product.description.trim(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            color: textColor.withOpacity(0.68),
                            fontSize: 10.5),
                      ),
                    ],
                    const SizedBox(height: 2),
                    Text(
                      product.restaurantName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.grey, fontSize: 10.5),
                    ),
                    if (pRating != null) ...[
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          Icon(Icons.star_rounded,
                              size: 14,
                              color:
                                  isDark ? Colors.amber : Colors.amber.shade700),
                          const SizedBox(width: 2),
                          Text(
                            '${pRating.toStringAsFixed(1)} ($pCount)',
                            style: TextStyle(
                              color: textColor.withOpacity(0.85),
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 4),
                    Text(
                      isVariable
                          ? 'يدوي (أدخل السعر)'
                          : (isLaterPriced
                              ? 'السعر يحدد لاحقاً من المندوب'
                              : '${state._formatPrice(product.price)} ر.ي'),
                      style: TextStyle(
                          color: accent,
                          fontWeight: FontWeight.bold,
                          fontSize: 12.5),
                    ),
                    const SizedBox(height: 6),
                    isVariable
                        ? SizedBox(
                            width: double.infinity,
                            height: 36,
                            child: ElevatedButton(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: accent,
                                padding: EdgeInsets.zero,
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(10)),
                              ),
                              onPressed: () => state._showEnterPriceDialog(
                                  context, appState, product),
                              child: Text('إدخال السعر',
                                  style: TextStyle(
                                      color:
                                          isDark ? Colors.black : Colors.white,
                                      fontSize: 12,
                                      fontWeight: FontWeight.bold)),
                            ),
                          )
                        : (qtyInCart == 0
                            ? SizedBox(
                                width: double.infinity,
                                height: 36,
                                child: ElevatedButton(
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: accent,
                                    padding: EdgeInsets.zero,
                                    shape: RoundedRectangleBorder(
                                        borderRadius:
                                            BorderRadius.circular(10)),
                                  ),
                                  onPressed: () {
                                    if (isLaterPriced) {
                                      appState.addToCart(CartItemModel(
                                        id: product.id,
                                        name:
                                            '${product.name} (السعر يحدد لاحقاً من المندوب)',
                                        price: 0.0,
                                        quantity: 1,
                                        restaurantId: product.restaurantName,
                                        imageUrl: product.imageUrl,
                                      ));
                                      HapticFeedback.lightImpact();
                                      state._showCleanSnackBar(
                                        context,
                                        'تمت إضافة ${product.name} للسلة (السعر يحدد لاحقاً من المندوب)',
                                        duration:
                                            const Duration(milliseconds: 900),
                                      );
                                    } else {
                                      state._handleProductTapOrAdd(
                                          context, appState, product);
                                    }
                                  },
                                  child: Text('إضافة',
                                      style: TextStyle(
                                          color: isDark
                                              ? Colors.black
                                              : Colors.white,
                                          fontSize: 12,
                                          fontWeight: FontWeight.bold)),
                                ),
                              )
                            : Container(
                                height: 36,
                                decoration: BoxDecoration(
                                    color: accent,
                                    borderRadius: BorderRadius.circular(10)),
                                child: Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceAround,
                                  children: [
                                    InkWell(
                                        onTap: () {
                                          HapticFeedback.selectionClick();
                                          appState.updateQuantity(
                                              product.id, -1);
                                        },
                                        child: Padding(
                                          padding: const EdgeInsets.all(6.0),
                                          child: Icon(Icons.remove,
                                              size: 16,
                                              color: isDark
                                                  ? Colors.black
                                                  : Colors.white),
                                        )),
                                    Text('$qtyInCart',
                                        style: TextStyle(
                                            color: isDark
                                                ? Colors.black
                                                : Colors.white,
                                            fontWeight: FontWeight.bold,
                                            fontSize: 13)),
                                    InkWell(
                                        onTap: () {
                                          HapticFeedback.selectionClick();
                                          appState.updateQuantity(
                                              product.id, 1);
                                        },
                                        child: Padding(
                                          padding: const EdgeInsets.all(6.0),
                                          child: Icon(Icons.add,
                                              size: 16,
                                              color: isDark
                                                  ? Colors.black
                                                  : Colors.white),
                                        )),
                                  ],
                                ),
                              )),
                  ],
                ),
              ),
            ),
          ),
        );
      },
        childCount: products.length,
        addAutomaticKeepAlives: false,
        addRepaintBoundaries: true,
      ),
    );
  }
}

class _CartTabView extends StatelessWidget {
  final _HomeScreenState state;
  final Color cardBg;
  final Color textColor;
  final Color accent;
  final bool isDark;

  const _CartTabView({
    required this.state,
    required this.cardBg,
    required this.textColor,
    required this.accent,
    required this.isDark,
  });

  @override
  Widget build(BuildContext context) {
    final appState = Provider.of<AppState>(context, listen: false);
    final hasUser = context.select<AppState, bool>((s) => s.userProfile != null);
    final cartItems =
        context.select<AppState, List<CartItemModel>>((s) => s.cartItems);
    final totalAmount = context.select<AppState, double>((s) => s.totalAmount);

    if (!hasUser) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.lock_outline, size: 70, color: accent),
              const SizedBox(height: 15),
              Text('يجب تسجيل الدخول للوصول إلى السلة ومتابعة طلباتك',
                  style: TextStyle(
                      color: textColor,
                      fontSize: 16,
                      fontWeight: FontWeight.bold),
                  textAlign: TextAlign.center),
              const SizedBox(height: 20),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: accent,
                  minimumSize: const Size(220, 48),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12)),
                ),
                onPressed: () {
                  Navigator.push(
                    context,
                    PageRouteBuilder(
                      pageBuilder: (context, animation, secondaryAnimation) =>
                          PhoneAuthScreen(
                        onLoginSuccess: () => Navigator.pop(context),
                      ),
                      transitionsBuilder:
                          (context, animation, secondaryAnimation, child) {
                        return FadeTransition(opacity: animation, child: child);
                      },
                    ),
                  );
                },
                child: Text('تسجيل الدخول برقم الهاتف',
                    style: TextStyle(
                        color: isDark ? Colors.black : Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 15)),
              ),
            ],
          ),
        ),
      );
    }

    if (cartItems.isEmpty) {
      return EmptyStateWidget(
        icon: Icons.shopping_cart_outlined,
        title: 'سلة المشتريات فارغة!',
        subtitle:
            'لم تقم بإضافة أي وجبات أو منتجات إلى السلة بعد. تصفح الأقسام واطلب ما تحب',
        buttonText: 'تصفح الأقسام والوجبات',
        onButtonPressed: () {
          state.setState(() => state._currentIndex = 0);
        },
      );
    }

    return Padding(
      padding: const EdgeInsets.all(16.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('سلة المشتريات والطلبات المجمعة',
              style: TextStyle(
                  color: accent, fontSize: 18, fontWeight: FontWeight.bold)),
          const SizedBox(height: 10),
          Expanded(
            child: ListView.builder(
              physics: const BouncingScrollPhysics(),
              itemCount: cartItems.length,
              itemBuilder: (context, index) {
                final CartItemModel item = cartItems[index];
                return Card(
                  color: cardBg,
                  margin: const EdgeInsets.symmetric(vertical: 6),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14)),
                  child: Padding(
                    padding: const EdgeInsets.all(12.0),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(item.name,
                                  style: TextStyle(
                                      color: textColor,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 14)),
                              if (item.restaurantId.trim().isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text('المطعم / المتجر: ${item.restaurantId}',
                                    style: TextStyle(
                                        color: accent.withOpacity(0.9),
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w600)),
                              ],
                              const SizedBox(height: 4),
                              Text(
                                  item.isVariablePrice
                                      ? 'السعر يحدده المندوب بعد مراجعة الطلب | الكمية: ${item.quantity}'
                                      : 'السعر: ${state._formatPrice(item.price)} ر.ي | الإجمالي: ${state._formatPrice(item.lineTotal)} ر.ي',
                                  style: TextStyle(
                                      color: item.isVariablePrice
                                          ? accent
                                          : Colors.grey,
                                      fontSize: 12,
                                      fontWeight: item.isVariablePrice
                                          ? FontWeight.w600
                                          : FontWeight.normal)),
                            ],
                          ),
                        ),
                        Row(
                          children: [
                            IconButton(
                              icon: Icon(Icons.remove_circle_outline,
                                  color: accent, size: 22),
                              onPressed: () {
                                HapticFeedback.lightImpact();
                                appState.updateQuantity(item.id, -1);
                              },
                            ),
                            Text('${item.quantity}',
                                style: TextStyle(
                                    color: textColor,
                                    fontWeight: FontWeight.bold,
                                    fontSize: 15)),
                            IconButton(
                              icon: Icon(Icons.add_circle_outline,
                                  color: accent, size: 22),
                              onPressed: () {
                                HapticFeedback.lightImpact();
                                appState.updateQuantity(item.id, 1);
                              },
                            ),
                            IconButton(
                              icon: const Icon(Icons.delete_outline,
                                  color: Colors.redAccent, size: 22),
                              onPressed: () => appState.removeFromCart(item.id),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
          const Divider(color: Colors.grey, height: 20),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('إجمالي السلة المجمعة:',
                  style:
                      TextStyle(color: textColor, fontWeight: FontWeight.bold)),
              Text('${state._formatPrice(totalAmount)} ر.ي',
                  style: TextStyle(
                      color: accent,
                      fontWeight: FontWeight.bold,
                      fontSize: 16)),
            ],
          ),
          const SizedBox(height: 15),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: accent,
              minimumSize: const Size(double.infinity, 48),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12)),
            ),
            onPressed: state._isSubmittingCheckout
                ? null
                : () {
                    if (state._isStoreClosedNow(appState)) {
                      state._showStoreClosedAlertDialog(
                          context, appState, cardBg, textColor);
                      return;
                    }
                    state._showCheckoutDialog(
                        context, appState, cardBg, textColor);
                  },
            child: Text(
                'الانتقال لتأكيد الطلب المجمع (${state._formatPrice(totalAmount)} ر.ي)',
                style: TextStyle(
                    color: isDark ? Colors.black : Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 15)),
          ),
        ],
      ),
    );
  }
}

class _OrdersTabView extends StatelessWidget {
  final _HomeScreenState state;
  final Color cardBg;
  final Color textColor;
  final Color accent;
  final bool isDark;

  const _OrdersTabView({
    required this.state,
    required this.cardBg,
    required this.textColor,
    required this.accent,
    required this.isDark,
  });

  String _getArabicStatus(String status) {
    switch (status) {
      case 'waitingForPricing':
        return 'بانتظار تحديد السعر من الإدارة';
      case 'pricingSentToCustomer':
      case 'pricing_sent_to_customer':
        return 'تم إرسال التسعيرة - بانتظار موافقتك';
      case 'waitingCourierApproval':
      case 'approvedByCustomer':
        return 'بانتظار قبول المندوب للطلب';
      case 'acceptedByCourier':
        return 'تم قبول الطلب من المندوب';
      case 'waitingPricing':
      case 'waiting_for_pricing':
      case 'pendingPricing':
        return 'بانتظار تسعير المنتجات من المندوب';
      case 'finalPricingSentToCustomer':
      case 'final_pricing_sent_to_customer':
        return 'تم تحديد السعر النهائي من المندوب - بانتظار موافقتك';
      case 'finalPricingApproved':
      case 'final_pricing_approved':
        return 'تمت موافقتك على السعر النهائي - جاري التجهيز والتوصيل';
      case 'onTheWay':
      case 'on_the_way':
        return 'المندوب في الطريق إليك';
      case 'arrivedToCustomer':
      case 'arrived':
        return 'وصل المندوب إلى موقعك';
      case 'delivered':
        return 'تم تسليم الطلب بنجاح';
      case 'cancelled':
      case 'cancelledByCustomer':
      case 'rejectedByCourier':
        return 'تم إلغاء الطلب';
      default:
        return status;
    }
  }

  String _getCustomerStatusExplanation(String status) {
    switch (status) {
      case 'waitingForPricing':
        return 'تم استلام طلبك بنجاح وهو الآن قيد المراجعة وتحديد رسوم التوصيل من قِبل الإدارة.';
      case 'pricingSentToCustomer':
      case 'pricing_sent_to_customer':
        return 'تم إرسال التسعيرة الخاصة بطلبك، يرجى تأكيد الموافقة أو الإلغاء لمتابعة التنفيذ.';
      case 'waitingCourierApproval':
      case 'approvedByCustomer':
        return 'تم تأكيد طلبك وجارٍ إسناده إلى أقرب مندوب متاح لتجهيز التوصيل.';
      case 'acceptedByCourier':
        return 'تم قبول طلبك من المندوب وجارٍ تجهيز أو استلام الأغراض.';
      case 'waitingPricing':
      case 'waiting_for_pricing':
      case 'pendingPricing':
        return 'يقوم المندوب حالياً بالاستعلام عن أسعار المنتجات وإرسال السعر النهائي لك للموافقة.';
      case 'finalPricingSentToCustomer':
      case 'final_pricing_sent_to_customer':
        return 'تم تحديد سعر المنتجات والتوصيل من المندوب، يرجى اعتماد الإجمالي النهائي لبدء التوصيل.';
      case 'finalPricingApproved':
      case 'final_pricing_approved':
        return 'تم اعتماد السعر النهائي بنجاح؛ المندوب الآن في مرحلة التجهيز والانطلاق لتوصيل طلبك.';
      case 'onTheWay':
      case 'on_the_way':
        return 'طلبك قيد التوصيل الآن في طريقه إلى موقعك، يرجى إبقاء هاتفك متاحاً.';
      case 'arrivedToCustomer':
      case 'arrived':
        return 'أفاد المندوب بوصوله إلى موقع التسليم، يرجى التوجه للاستلام.';
      case 'delivered':
        return 'تم تسليم الطلب وإتمام العملية بنجاح. نسعد بتقييمك للخدمة.';
      case 'cancelled':
      case 'cancelledByCustomer':
      case 'rejectedByCourier':
        return 'تم إلغاء هذا الطلب ولا توجد أي إجراءات توصيل جارية عليه.';
      default:
        return 'طلبك قيد المتابعة والمعالجة من قِبل فريق FAST.';
    }
  }

  Widget _buildDetailBlock({
    required IconData icon,
    required String label,
    required String value,
    Color? valueColor,
    bool boldValue = false,
  }) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF141414) : Colors.grey.shade50,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.grey.withOpacity(0.2)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 15, color: accent),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  color: accent,
                  fontSize: 11.5,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          SelectableText(
            value,
            style: TextStyle(
              color: valueColor ?? textColor,
              fontSize: 12.5,
              height: 1.45,
              fontWeight: boldValue ? FontWeight.bold : FontWeight.normal,
            ),
          ),
        ],
      ),
    );
  }

  void _showCustomerStatusDetailsSheet(
      BuildContext context, AppState appState, Map<dynamic, dynamic> order) {
    final status = order['status']?.toString() ?? '';
    final arabicStatus = _getArabicStatus(status);
    final explanation = _getCustomerStatusExplanation(status);
    final formattedAddress = state.formatLocationAddress(order['address']);
    final structuredItems = state.extractStructuredOrderItems(order);
    final itemsText = structuredItems['formattedText'] as String;
    final int totalItemsCount = structuredItems['totalCount'] as int;
    final financials = state.extractOrderFinancials(order);
    final double deliveryFee = financials['deliveryFee'] ?? 0.0;
    final double finalProductsPrice = financials['productsPrice'] ?? 0.0;
    final double grandTotal = financials['grandTotal'] ?? 0.0;

    final intOrderId = int.tryParse(order['id']?.toString() ?? '') ?? 0;
    final formattedOrderCode =
        formatUnifiedOrderCode(order['id'], isAdmin: false);
    final courierName =
        (order['assigned_courier'] ?? order['courier_name'] ?? 'مندوب التوصيل')
            .toString();
    final courierId = order['courier_id']?.toString();
    final restaurantInfo = state._resolveRestaurantOrderInfo(appState, order);
    final bool isRestaurantOrder = restaurantInfo['isRestaurant'] as bool;
    final String detectedRestaurantName =
        restaurantInfo['restaurantName'] as String;
    final String paymentMethodText =
        (order['payment_method']?.toString() == 'cash' ||
                order['payment_method'] == null)
            ? 'الدفع نقداً عند الاستلام'
            : order['payment_method'].toString();
    final String orderTimeText =
        OrderTimeHelper.formatDateTime(order['created_at']);

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetCtx) => Directionality(
        textDirection: TextDirection.rtl,
        child: Consumer<AppState>(
          builder: (ctx, liveState, _) {
            final isRated = liveState.ratedCourierOrderIds.contains(intOrderId);
            final existingStars = liveState.ratedCourierOrderStars[intOrderId];

            return Container(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(ctx).size.height * 0.88,
              ),
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
              decoration: BoxDecoration(
                color: cardBg,
                borderRadius:
                    const BorderRadius.vertical(top: Radius.circular(24)),
                border: Border.all(color: accent.withOpacity(0.45)),
              ),
              child: SingleChildScrollView(
                physics: const BouncingScrollPhysics(),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.receipt_long_rounded, color: accent),
                            const SizedBox(width: 8),
                            Text(
                              'تفاصيل الطلب $formattedOrderCode',
                              style: TextStyle(
                                color: accent,
                                fontWeight: FontWeight.bold,
                                fontSize: 16,
                              ),
                            ),
                          ],
                        ),
                        IconButton(
                          onPressed: () => Navigator.pop(sheetCtx),
                          icon: const Icon(Icons.close, color: Colors.grey),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    CustomerCurvedOrderTrackingCard(
                      orderId: order['id'],
                      status: status,
                      courierId: courierId,
                      courierName: courierName,
                      isRated: isRated,
                      existingRating: existingStars,
                      onSubmitRating: (stars, comment, tags) async {
                        final combinedComment = [
                          if (tags.isNotEmpty) tags.join(' • '),
                          if (comment.trim().isNotEmpty) comment.trim(),
                        ].join(' — ');
                        await liveState.submitCourierRating(
                          orderId: order['id'].toString(),
                          courierName: courierName,
                          rating: stars.toDouble(),
                          reviewText: combinedComment,
                        );
                        if (context.mounted) {
                          state._showCleanSnackBar(
                            context,
                            'شكراً لتقييمك! تم إرسال تقييمك للمندوب بنجاح ⭐',
                          );
                        }
                      },
                    ),
                    const SizedBox(height: 12),
                    _buildDetailBlock(
                      icon: Icons.storefront_rounded,
                      label: 'المطعم / المتجر وإجمالي العدد',
                      value:
                          'اسم المطعم / المتجر: $detectedRestaurantName\nإجمالي عدد الأصناف: $totalItemsCount',
                      valueColor: accent,
                      boldValue: true,
                    ),
                    _buildDetailBlock(
                      icon: Icons.info_outline,
                      label: 'حالة الطلب الحالية',
                      value: '$arabicStatus\n$explanation',
                      valueColor: Colors.green,
                      boldValue: true,
                    ),
                    _buildDetailBlock(
                      icon: Icons.shopping_bag_outlined,
                      label: 'المنتجات والأصناف المطلوبة (حسب المطعم)',
                      value: itemsText,
                      boldValue: true,
                    ),
                    _buildDetailBlock(
                      icon: Icons.location_on_outlined,
                      label: 'عنوان التوصيل',
                      value: formattedAddress,
                    ),
                    _buildDetailBlock(
                      icon: Icons.payments_outlined,
                      label: 'الملخص المالي وطريقة الدفع',
                      value:
                          'سعر المنتجات: ${finalProductsPrice.toStringAsFixed(0)} ر.ي\n'
                          'رسوم التوصيل: ${deliveryFee.toStringAsFixed(0)} ر.ي\n'
                          'الإجمالي الكلي: ${grandTotal.toStringAsFixed(0)} ر.ي\n'
                          'طريقة الدفع: $paymentMethodText',
                      boldValue: true,
                    ),
                    _buildDetailBlock(
                      icon: Icons.access_time_rounded,
                      label: 'وقت إنشاء الطلب',
                      value: orderTimeText,
                    ),
                    if (isRestaurantOrder) ...[
                      const SizedBox(height: 6),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            side: BorderSide(color: accent),
                            foregroundColor: accent,
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          onPressed: () {
                            Navigator.pop(sheetCtx);
                            state._showRestaurantRatingDialog(
                              context,
                              liveState,
                              order['id'].toString(),
                              detectedRestaurantName,
                              cardBg,
                              textColor,
                            );
                          },
                          icon: const Icon(Icons.restaurant_menu, size: 18),
                          label: Text(
                            'تقييم مطعم ($detectedRestaurantName)',
                            style: const TextStyle(
                                fontWeight: FontWeight.bold, fontSize: 12.5),
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: accent,
                          foregroundColor: isDark ? Colors.black : Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        onPressed: () => Navigator.pop(sheetCtx),
                        child: const Text('إغلاق التفاصيل',
                            style: TextStyle(
                                fontWeight: FontWeight.bold, fontSize: 14)),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final appState = Provider.of<AppState>(context, listen: false);
    final customerOrders =
        context.select<AppState, List<dynamic>>((s) => s.customerOrders);

    return Column(
      children: [
        Container(
          margin: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: cardBg,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: accent.withOpacity(0.6), width: 1.5),
            boxShadow: [
              BoxShadow(
                  color: Colors.black.withOpacity(0.1),
                  blurRadius: 6,
                  offset: const Offset(0, 2)),
            ],
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Icon(Icons.account_balance_wallet, color: accent, size: 24),
                  const SizedBox(width: 10),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('حساب حاسب الكريمي (للدفع الإلكتروني):',
                          style: TextStyle(
                              color: accent,
                              fontSize: 11,
                              fontWeight: FontWeight.bold)),
                      const SizedBox(height: 2),
                      Text(_HomeScreenState._karimiAccountNumber,
                          style: TextStyle(
                              color: textColor,
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                              letterSpacing: 1.2)),
                    ],
                  ),
                ],
              ),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: accent,
                  foregroundColor: isDark ? Colors.black : Colors.white,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8)),
                ),
                onPressed: () {
                  Clipboard.setData(const ClipboardData(
                      text: _HomeScreenState._karimiAccountNumber));
                  state._showCleanSnackBar(context,
                      'تم نسخ رقم حاسب الكريمي (${_HomeScreenState._karimiAccountNumber}) بنجاح');
                },
                icon: const Icon(Icons.copy, size: 14),
                label: const Text('نسخ الحساب',
                    style:
                        TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
              ),
            ],
          ),
        ),
        Expanded(
          child: customerOrders.isEmpty
              ? EmptyStateWidget(
                  icon: Icons.receipt_long_outlined,
                  title: 'لا توجد طلبات سابقة!',
                  subtitle:
                      'لم تقم بإنشاء أي طلبات معنا حتى الآن. ابدأ طلبك الأول الآن واستمتع بأسرع خدمة توصيل في تعز',
                  buttonText: 'اطلب الآن',
                  onButtonPressed: () {
                    state._resetToHomeView(
                        clearSearch: true, animateScroll: true);
                  },
                )
              : ListView.builder(
                  physics: const BouncingScrollPhysics(),
                  padding: const EdgeInsets.all(16),
                  itemCount: customerOrders.length,
                  itemBuilder: (context, index) {
                    final order = customerOrders[index];
                    final rawOrderId = order['id']?.toString() ?? '';
                    final formattedOrderCode =
                        formatUnifiedOrderCode(rawOrderId, isAdmin: false);
                    final status = order['status']?.toString() ?? '';
                    final arabicStatus = _getArabicStatus(status);
                    final explanation = _getCustomerStatusExplanation(status);
                    final String assignedCourierName =
                        order['assigned_courier'] ?? 'المندوب';
                    final restaurantInfo =
                        state._resolveRestaurantOrderInfo(appState, order);
                    final bool isRestaurantOrder =
                        restaurantInfo['isRestaurant'] as bool;
                    final String detectedRestaurantName =
                        restaurantInfo['restaurantName'] as String;
                    final formattedAddress =
                        state.formatLocationAddress(order['address']);
                    final structuredItems =
                        state.extractStructuredOrderItems(order);
                    final itemsText =
                        structuredItems['formattedText'] as String;
                    final int totalItemsCount =
                        structuredItems['totalCount'] as int;
                    final financials = state.extractOrderFinancials(order);
                    final double deliveryFee = financials['deliveryFee'] ?? 0.0;
                    final double finalProductsPrice =
                        financials['productsPrice'] ?? 0.0;
                    final double grandTotal = financials['grandTotal'] ?? 0.0;

                    final bool isAdminInitialPricing =
                        status == 'pricingSentToCustomer' ||
                            status == 'pricing_sent_to_customer';
                    final bool isFinalVariablePricing =
                        status == 'finalPricingSentToCustomer' ||
                            status == 'final_pricing_sent_to_customer';
                    final bool isWaitingCourierPricing =
                        status == 'waitingPricing' ||
                            status == 'waiting_for_pricing' ||
                            status == 'pendingPricing';

                    return Card(
                      color: cardBg,
                      margin: const EdgeInsets.symmetric(vertical: 8),
                      elevation: 3,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                        side: BorderSide(color: accent.withOpacity(0.3)),
                      ),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(16),
                        onTap: () => _showCustomerStatusDetailsSheet(
                            context, appState, order),
                        child: Padding(
                          padding: const EdgeInsets.all(16.0),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Row(
                                    children: [
                                      Text('طلب $formattedOrderCode',
                                          style: TextStyle(
                                              color: accent,
                                              fontWeight: FontWeight.bold,
                                              fontSize: 16)),
                                      const SizedBox(width: 8),
                                      Icon(Icons.info_outline,
                                          color: accent, size: 17),
                                    ],
                                  ),
                                  Row(
                                    children: [
                                      IconButton(
                                        style: IconButton.styleFrom(
                                            backgroundColor: Colors.black12),
                                        icon: Icon(Icons.share,
                                            color: accent, size: 18),
                                        tooltip: 'مشاركة الفاتورة',
                                        onPressed: () {
                                          final invoiceText =
                                              '''فاتورة تطبيق FAST - تعز
رقم الطلب: $formattedOrderCode
المطعم / المتجر: $detectedRestaurantName
إجمالي العدد: $totalItemsCount
المنتجات:
$itemsText
العنوان: $formattedAddress
سعر المنتجات: ${finalProductsPrice.toStringAsFixed(0)} ر.ي
رسوم التوصيل: ${deliveryFee.toStringAsFixed(0)} ر.ي
الإجمالي الكلي: ${grandTotal.toStringAsFixed(0)} ر.ي
الحالة: $arabicStatus''';
                                          Share.share(invoiceText);
                                        },
                                      ),
                                      const SizedBox(width: 6),
                                      ElevatedButton.icon(
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor:
                                              accent.withOpacity(0.16),
                                          foregroundColor: accent,
                                          elevation: 0,
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 10, vertical: 6),
                                          minimumSize: Size.zero,
                                          tapTargetSize:
                                              MaterialTapTargetSize.shrinkWrap,
                                          shape: RoundedRectangleBorder(
                                            borderRadius:
                                                BorderRadius.circular(10),
                                            side: BorderSide(
                                                color: accent.withOpacity(0.45)),
                                          ),
                                        ),
                                        icon: const Icon(Icons.chat_rounded,
                                            size: 16),
                                        label: const Text(
                                          'المحادثة',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                        onPressed: () {
                                          Navigator.push(
                                            context,
                                            PageRouteBuilder(
                                              pageBuilder: (context, animation,
                                                      secondaryAnimation) =>
                                                  ChatScreen(
                                                orderId: order['id'].toString(),
                                                userRole: 'customer',
                                                targetChat: 'unified_order_chat',
                                              ),
                                              transitionsBuilder: (context,
                                                  animation,
                                                  secondaryAnimation,
                                                  child) {
                                                return FadeTransition(
                                                    opacity: animation,
                                                    child: child);
                                              },
                                            ),
                                          );
                                        },
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 6),
                                decoration: BoxDecoration(
                                  color: accent.withOpacity(0.12),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Row(
                                  children: [
                                    Icon(Icons.storefront,
                                        size: 15, color: accent),
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: Text(
                                        'المطعم / المتجر: $detectedRestaurantName • العدد: $totalItemsCount',
                                        style: TextStyle(
                                          color: accent,
                                          fontWeight: FontWeight.bold,
                                          fontSize: 12,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 8),
                              Text('المنتجات:\n$itemsText',
                                  style: TextStyle(
                                      color: textColor.withOpacity(0.85),
                                      fontSize: 13,
                                      height: 1.4)),
                              const SizedBox(height: 6),
                              Text('العنوان: $formattedAddress',
                                  style: const TextStyle(
                                      color: Colors.grey, fontSize: 12)),
                              const SizedBox(height: 8),
                              Text(
                                'سعر المنتجات: ${finalProductsPrice.toStringAsFixed(0)} ر.ي • رسوم التوصيل: ${deliveryFee.toStringAsFixed(0)} ر.ي',
                                style: TextStyle(
                                    color: textColor.withOpacity(0.85),
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600),
                              ),
                              Text(
                                'الإجمالي الكلي: ${grandTotal.toStringAsFixed(0)} ر.ي',
                                style: TextStyle(
                                    color: accent,
                                    fontWeight: FontWeight.bold,
                                    fontSize: 14),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                  'تاريخ الإنشاء: ${OrderTimeHelper.formatDateTime(order['created_at'])}',
                                  style: const TextStyle(
                                      color: Colors.grey, fontSize: 11)),
                              const Divider(color: Colors.grey, height: 18),
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: accent.withOpacity(0.08),
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                      color: accent.withOpacity(0.25)),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      mainAxisAlignment:
                                          MainAxisAlignment.spaceBetween,
                                      children: [
                                        Expanded(
                                          child: Text(
                                            'الحالة: $arabicStatus',
                                            style: TextStyle(
                                                color: accent,
                                                fontWeight: FontWeight.bold,
                                                fontSize: 13),
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        Text(
                                          'توضيح الحالة ◀',
                                          style: TextStyle(
                                              color: accent,
                                              fontSize: 11,
                                              fontWeight: FontWeight.bold),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      explanation,
                                      style: TextStyle(
                                        color: textColor.withOpacity(0.8),
                                        fontSize: 11.5,
                                        height: 1.35,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (isWaitingCourierPricing) ...[
                                const SizedBox(height: 12),
                                Container(
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: accent.withOpacity(0.12),
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                        color: accent.withOpacity(0.4)),
                                  ),
                                  child: Row(
                                    children: [
                                      Icon(Icons.hourglass_top_rounded,
                                          color: accent, size: 18),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: Text(
                                          'يقوم المندوب حالياً بتسعير المنتجات المطلوبة وإرسال السعر النهائي لك للموافقة.',
                                          style: TextStyle(
                                              color: accent,
                                              fontSize: 12,
                                              fontWeight: FontWeight.w600),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                              if (isAdminInitialPricing ||
                                  isFinalVariablePricing) ...[
                                const SizedBox(height: 12),
                                Row(
                                  children: [
                                    Expanded(
                                      child: ElevatedButton(
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor: Colors.green,
                                          shape: RoundedRectangleBorder(
                                              borderRadius:
                                                  BorderRadius.circular(10)),
                                        ),
                                        onPressed: () async {
                                          if (isFinalVariablePricing) {
                                            await appState.customerApprovePricing(
                                                order['id']);
                                          } else {
                                            await appState.customerConfirmOrder(
                                                order['id']);
                                          }
                                          if (context.mounted) {
                                            state._showCleanSnackBar(
                                              context,
                                              isFinalVariablePricing
                                                  ? 'تمت الموافقة على السعر النهائي للطلب!'
                                                  : 'تم تأكيد الطلب وإرساله للمندوب!',
                                            );
                                          }
                                        },
                                        child: Text(
                                            isFinalVariablePricing
                                                ? 'موافقة على السعر النهائي'
                                                : 'موافقة على التسعيرة',
                                            style: const TextStyle(
                                                color: Colors.white,
                                                fontWeight: FontWeight.bold,
                                                fontSize: 12)),
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: ElevatedButton(
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor: Colors.redAccent,
                                          shape: RoundedRectangleBorder(
                                              borderRadius:
                                                  BorderRadius.circular(10)),
                                        ),
                                        onPressed: () async {
                                          await appState
                                              .customerCancelOrder(order['id']);
                                          if (context.mounted) {
                                            state._showCleanSnackBar(
                                                context, 'تم رفض الطلب');
                                          }
                                        },
                                        child: const Text('رفض الطلب',
                                            style: TextStyle(
                                                color: Colors.white,
                                                fontWeight: FontWeight.bold,
                                                fontSize: 12)),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                              if (status == 'onTheWay' ||
                                  status == 'on_the_way' ||
                                  status == 'arrivedToCustomer' ||
                                  status == 'arrived') ...[
                                const SizedBox(height: 10),
                                SizedBox(
                                  width: double.infinity,
                                  child: ElevatedButton.icon(
                                    style: ElevatedButton.styleFrom(
                                      backgroundColor: accent,
                                      foregroundColor:
                                          isDark ? Colors.black : Colors.white,
                                      shape: RoundedRectangleBorder(
                                          borderRadius:
                                              BorderRadius.circular(10)),
                                    ),
                                    onPressed: () {
                                      Navigator.push(
                                        context,
                                        PageRouteBuilder(
                                          pageBuilder: (context, animation,
                                                  secondaryAnimation) =>
                                              OrderTrackingScreen(
                                                  orderIdParam:
                                                      order['id'].toString()),
                                          transitionsBuilder: (context,
                                              animation,
                                              secondaryAnimation,
                                              child) {
                                            return FadeTransition(
                                                opacity: animation,
                                                child: child);
                                          },
                                        ),
                                      );
                                    },
                                    icon: Icon(
                                        Icons.delivery_dining,
                                        color: isDark
                                            ? Colors.black
                                            : Colors.white),
                                    label: const Text('متابعة حالة التوصيل',
                                        style: TextStyle(
                                            fontWeight: FontWeight.bold)),
                                  ),
                                ),
                              ],
                              if (status == 'delivered') ...[
                                const SizedBox(height: 12),
                                Row(
                                  children: [
                                    Expanded(
                                      child: OutlinedButton.icon(
                                        style: OutlinedButton.styleFrom(
                                          side: BorderSide(color: accent),
                                          shape: RoundedRectangleBorder(
                                              borderRadius:
                                                  BorderRadius.circular(10)),
                                        ),
                                        onPressed: () => state._showRatingDialog(
                                            context,
                                            appState,
                                            order['id'].toString(),
                                            assignedCourierName,
                                            cardBg,
                                            textColor),
                                        icon: Icon(Icons.star,
                                            color: accent, size: 18),
                                        label: Text('تقييم المندوب',
                                            style: TextStyle(
                                                color: accent,
                                                fontWeight: FontWeight.bold,
                                                fontSize: 12)),
                                      ),
                                    ),
                                    if (isRestaurantOrder) ...[
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: OutlinedButton.icon(
                                          style: OutlinedButton.styleFrom(
                                            side: BorderSide(color: accent),
                                            shape: RoundedRectangleBorder(
                                                borderRadius:
                                                    BorderRadius.circular(10)),
                                          ),
                                          onPressed: () => state
                                              ._showRestaurantRatingDialog(
                                                  context,
                                                  appState,
                                                  order['id'].toString(),
                                                  detectedRestaurantName,
                                                  cardBg,
                                                  textColor),
                                          icon: Icon(Icons.restaurant_menu,
                                              color: accent, size: 18),
                                          label: Text('تقييم المطعم',
                                              style: TextStyle(
                                                  color: accent,
                                                  fontWeight: FontWeight.bold,
                                                  fontSize: 12)),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _ProfileTabView extends StatelessWidget {
  final _HomeScreenState state;
  final Color cardBg;
  final Color textColor;
  final Color accent;
  final bool isDark;

  const _ProfileTabView({
    required this.state,
    required this.cardBg,
    required this.textColor,
    required this.accent,
    required this.isDark,
  });

  @override
  Widget build(BuildContext context) {
    final appState = Provider.of<AppState>(context, listen: false);
    final userProfile =
        context.select<AppState, Map<String, dynamic>?>((s) => s.userProfile);
    final hasUser = userProfile != null;
    final String? staffRole = state._detectedStaffRole;
    if (hasUser && staffRole == null) {
      state._scheduleStaffRecheck(appState);
    }
    if (hasUser || appState.currentCourier != null) {
      state._scheduleCourierProbe(appState);
    }

    final String? profileAddress = userProfile?['address']?.toString();
    final String displayProfileAddress = (profileAddress != null &&
            profileAddress.trim().isNotEmpty &&
            !state._isWasalliRouteText(profileAddress))
        ? profileAddress.trim()
        : 'تعز - لم يتم تحديد عنوان بعد';

    return SingleChildScrollView(
      physics: const BouncingScrollPhysics(),
      padding: const EdgeInsets.all(20.0),
      child: Column(
        children: [
          if (hasUser && staffRole != null) ...[
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 16),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: staffRole == 'admin'
                      ? [
                          const Color(0xFF0D47A1),
                          const Color(0xFF1976D2),
                        ]
                      : [
                          const Color(0xFF1B5E20),
                          const Color(0xFF2E7D32),
                        ],
                ),
                borderRadius: BorderRadius.circular(16),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withOpacity(0.18),
                    blurRadius: 8,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.18),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      staffRole == 'admin'
                          ? Icons.admin_panel_settings_rounded
                          : Icons.delivery_dining_rounded,
                      color: Colors.white,
                      size: 26,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          staffRole == 'admin'
                              ? 'حساب مشرف / إدارة'
                              : 'حساب مندوب توصيل',
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                            fontSize: 14.5,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          staffRole == 'admin'
                              ? 'تم التعرف على صلاحيات الإدارة تلقائياً لرقم هاتفك'
                              : 'تم التعرف على صلاحيات المندوب تلقائياً لرقم هاتفك',
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 11.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.amber,
                      foregroundColor: Colors.black,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 10),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    onPressed: () =>
                        state._openDetectedStaffPanel(context, appState),
                    icon: const Icon(Icons.login_rounded, size: 18),
                    label: Text(
                      staffRole == 'admin' ? 'لوحة الإدارة' : 'لوحة المندوب',
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 12.5,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          // بطاقة المندوب مستقلة: تظهر حتى لو كان نفس الرقم مشرفاً، أو دخل
          // المندوب باسم مستخدم دون أن يتطابق رقمه مع ملفه الشخصي.
          if (state._staffIsCourier && staffRole != 'courier')
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 16),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF1B5E20), Color(0xFF2E7D32)],
                ),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Row(
                children: [
                  const Icon(Icons.delivery_dining_rounded,
                      color: Colors.white, size: 30),
                  const SizedBox(width: 12),
                  const Expanded(
                    child: Text(
                      'حساب مندوب توصيل',
                      style: TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 14.5,
                      ),
                    ),
                  ),
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.amber,
                      foregroundColor: Colors.black,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    onPressed: () => state._openCourierPanel(context, appState),
                    icon: const Icon(Icons.login_rounded, size: 18),
                    label: const Text('لوحة المندوب',
                        style: TextStyle(
                            fontWeight: FontWeight.bold, fontSize: 12.5)),
                  ),
                ],
              ),
            ),
          CircleAvatar(
            radius: 46,
            backgroundColor: accent.withOpacity(0.2),
            child: Icon(Icons.person, size: 52, color: accent),
          ),
          const SizedBox(height: 15),
          if (!hasUser) ...[
            Text('لم تقم بتسجيل الدخول بعد',
                style: TextStyle(
                    color: textColor,
                    fontSize: 18,
                    fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text(
                'سجل الدخول برقم هاتفك لحفظ بياناتك، متابعة طلباتك، واستخدام المفضلة',
                style: TextStyle(color: Colors.grey, fontSize: 13),
                textAlign: TextAlign.center),
            const SizedBox(height: 20),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: accent,
                minimumSize: const Size(240, 48),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
              ),
              onPressed: () {
                Navigator.push(
                  context,
                  PageRouteBuilder(
                    pageBuilder: (context, animation, secondaryAnimation) =>
                        PhoneAuthScreen(
                      onLoginSuccess: () => Navigator.pop(context),
                    ),
                    transitionsBuilder:
                        (context, animation, secondaryAnimation, child) {
                      return FadeTransition(opacity: animation, child: child);
                    },
                  ),
                );
              },
              icon: Icon(Icons.phone_android,
                  color: isDark ? Colors.black : Colors.white),
              label: Text('تسجيل الدخول برقم الهاتف',
                  style: TextStyle(
                      color: isDark ? Colors.black : Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 15)),
            ),
          ] else ...[
            Text(userProfile['name'] ?? 'مستخدم FAST',
                style: TextStyle(
                    color: textColor,
                    fontSize: 20,
                    fontWeight: FontWeight.bold)),
            const SizedBox(height: 5),
            Text('رقم الهاتف: ${userProfile['phone'] ?? ''}',
                style: TextStyle(color: accent, fontSize: 14)),
            const SizedBox(height: 5),
            Text('العنوان: $displayProfileAddress',
                style: const TextStyle(color: Colors.grey, fontSize: 13),
                textAlign: TextAlign.center),
            const SizedBox(height: 18),
            Card(
              color: cardBg,
              margin: const EdgeInsets.symmetric(vertical: 6),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12)),
              child: ListTile(
                leading: Icon(Icons.edit, color: accent),
                title: Text('تعديل بيانات الحساب',
                    style: TextStyle(
                        color: textColor,
                        fontWeight: FontWeight.bold,
                        fontSize: 14)),
                trailing:
                    const Icon(Icons.arrow_forward_ios, color: Colors.grey, size: 16),
                onTap: () async {
                  final updated = await Navigator.push(
                    context,
                    PageRouteBuilder(
                      pageBuilder: (context, animation, secondaryAnimation) =>
                          const EditProfileScreen(),
                      transitionsBuilder:
                          (context, animation, secondaryAnimation, child) {
                        return FadeTransition(opacity: animation, child: child);
                      },
                    ),
                  );
                  if (updated == true && context.mounted) {
                    state._lastSyncedProfileSignature = '';
                    state._syncLockedProfileControllers(appState,
                        forceRefreshAddress: true);
                    state.setState(() {});
                  }
                },
              ),
            ),
            Card(
              color: cardBg,
              margin: const EdgeInsets.symmetric(vertical: 6),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12)),
              child: ListTile(
                leading: Icon(Icons.location_on, color: accent),
                title: Text('عناويني المحفوظة وإضافة عنوان جديد',
                    style: TextStyle(
                        color: textColor,
                        fontWeight: FontWeight.bold,
                        fontSize: 14)),
                trailing:
                    const Icon(Icons.arrow_forward_ios, color: Colors.grey, size: 16),
                onTap: () {
                  Navigator.push(
                    context,
                    PageRouteBuilder(
                      pageBuilder: (context, animation, secondaryAnimation) =>
                          const AddressesScreen(),
                      transitionsBuilder:
                          (context, animation, secondaryAnimation, child) {
                        return FadeTransition(opacity: animation, child: child);
                      },
                    ),
                  );
                },
              ),
            ),
            Card(
              color: cardBg,
              margin: const EdgeInsets.symmetric(vertical: 6),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12)),
              child: ListTile(
                leading: Icon(Icons.add_location_alt_rounded, color: accent),
                title: Text('إضافة عنوان جديد عبر الخريطة',
                    style: TextStyle(
                        color: textColor,
                        fontWeight: FontWeight.bold,
                        fontSize: 14)),
                trailing:
                    const Icon(Icons.arrow_forward_ios, color: Colors.grey, size: 16),
                onTap: () => state._openAddNewAddressFlow(context, appState),
              ),
            ),
            Card(
              color: cardBg,
              margin: const EdgeInsets.symmetric(vertical: 6),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12)),
              child: ListTile(
                leading: const Icon(Icons.favorite, color: Colors.redAccent),
                title: Text('قائمة المفضلة',
                    style: TextStyle(
                        color: textColor,
                        fontWeight: FontWeight.bold,
                        fontSize: 14)),
                trailing:
                    const Icon(Icons.arrow_forward_ios, color: Colors.grey, size: 16),
                onTap: () {
                  Navigator.push(
                    context,
                    PageRouteBuilder(
                      pageBuilder: (context, animation, secondaryAnimation) =>
                          const FavoritesScreen(),
                      transitionsBuilder:
                          (context, animation, secondaryAnimation, child) {
                        return FadeTransition(opacity: animation, child: child);
                      },
                    ),
                  );
                },
              ),
            ),
          ],
          Card(
            color: cardBg,
            margin: const EdgeInsets.symmetric(vertical: 6),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: ListTile(
              leading: Icon(Icons.help_outline, color: accent),
              title: Text('كيفية الاستخدام',
                  style: TextStyle(
                      color: textColor,
                      fontWeight: FontWeight.bold,
                      fontSize: 14)),
              trailing:
                  const Icon(Icons.arrow_forward_ios, color: Colors.grey, size: 16),
              onTap: () =>
                  state._showHowToUseDialog(context, appState, cardBg, textColor),
            ),
          ),
          Card(
            color: cardBg,
            margin: const EdgeInsets.symmetric(vertical: 6),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: ListTile(
              leading: Icon(Icons.support_agent, color: accent),
              title: Text('اتصل بنا وخدمة العملاء',
                  style: TextStyle(
                      color: textColor,
                      fontWeight: FontWeight.bold,
                      fontSize: 14)),
              trailing:
                  const Icon(Icons.arrow_forward_ios, color: Colors.grey, size: 16),
              onTap: () => state._showContactUsDialog(
                  context, appState, cardBg, textColor),
            ),
          ),
          // روابط Google Play: سياسة الخصوصية + طلب حذف الحساب (داخل التطبيق)
          if (AppConstants.privacyPolicyUrl.isNotEmpty)
            Card(
              color: cardBg,
              margin: const EdgeInsets.symmetric(vertical: 6),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12)),
              child: ListTile(
                leading: Icon(Icons.privacy_tip_outlined, color: accent),
                title: Text('سياسة الخصوصية',
                    style: TextStyle(
                        color: textColor,
                        fontWeight: FontWeight.bold,
                        fontSize: 14)),
                trailing: const Icon(Icons.arrow_forward_ios,
                    color: Colors.grey, size: 16),
                onTap: () => launchUrl(Uri.parse(AppConstants.privacyPolicyUrl),
                    mode: LaunchMode.externalApplication),
              ),
            ),
          if (hasUser && AppConstants.accountDeletionUrl.isNotEmpty)
            Card(
              color: cardBg,
              margin: const EdgeInsets.symmetric(vertical: 6),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12)),
              child: ListTile(
                leading: const Icon(Icons.delete_forever_outlined,
                    color: Colors.redAccent),
                title: Text('طلب حذف حسابي وبياناتي',
                    style: TextStyle(
                        color: textColor,
                        fontWeight: FontWeight.bold,
                        fontSize: 14)),
                trailing: const Icon(Icons.arrow_forward_ios,
                    color: Colors.grey, size: 16),
                onTap: () => launchUrl(
                    Uri.parse(AppConstants.accountDeletionUrl),
                    mode: LaunchMode.externalApplication),
              ),
            ),
          Card(
            color: cardBg,
            margin: const EdgeInsets.symmetric(vertical: 6),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: SwitchListTile(
              // النص والأيقونة يعكسان المظهر الذي سيتم التحويل إليه عند الضغط.
              title: Text(
                  isDark ? 'الوضع النهاري للتطبيق' : 'الوضع الليلي للتطبيق',
                  style: TextStyle(
                      color: textColor,
                      fontWeight: FontWeight.bold,
                      fontSize: 14)),
              subtitle: Text(
                  isDark
                      ? 'المظهر الحالي: داكن'
                      : 'المظهر الحالي: فاتح',
                  style: const TextStyle(color: Colors.grey, fontSize: 11.5)),
              value: isDark,
              activeColor: accent,
              secondary: Icon(isDark ? Icons.light_mode : Icons.dark_mode,
                  color: accent),
              onChanged: (val) {
                state._toggleDarkModeSafe(appState, val);
                state.setState(() {});
              },
            ),
          ),
          if (hasUser) ...[
            const SizedBox(height: 12),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.redAccent,
                minimumSize: const Size(double.infinity, 48),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
              ),
              onPressed: () async {
                await state._logoutCustomerSafe(appState);
                state._lastCheckedStaffPhone = '';
                state._detectedCourierRecord = null;
                state._detectedStaffRole = null;
                state._staffIsCourier = false;
                state._courierExtraRecord = null;
                if (context.mounted) {
                  state._showCleanSnackBar(context, 'تم تسجيل الخروج بنجاح');
                }
              },
              icon: const Icon(Icons.logout, color: Colors.white),
              label: const Text('تسجيل الخروج من الحساب',
                  style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 15)),
            ),
          ],
          const SizedBox(height: 24),
          Center(
            child: Text(
              'جميع الحقوق محفوظة © ${DateTime.now().year} تطبيق FAST',
              style: const TextStyle(color: Colors.grey, fontSize: 11),
            ),
          ),
        ],
      ),
    );
  }
}
