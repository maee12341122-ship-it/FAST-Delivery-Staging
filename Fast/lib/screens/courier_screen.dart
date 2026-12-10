import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../providers/app_state.dart';
import 'order_time_helper.dart';
import 'chat_screen.dart';
import 'order_tracking_screen.dart';
import 'home_screen.dart';
import '../services/notification_service.dart';
import '../utils/order_text_utils.dart';

class _CourierOrderLineItem {
  final String name;
  final String quantityText;
  final String priceText;

  const _CourierOrderLineItem({
    required this.name,
    required this.quantityText,
    required this.priceText,
  });
}

class _CourierOrderSectionGroup {
  final String sectionTitle;
  final String sectionKind;
  final List<_CourierOrderLineItem> items;

  const _CourierOrderSectionGroup({
    required this.sectionTitle,
    required this.sectionKind,
    required this.items,
  });
}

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

class CourierScreen extends StatefulWidget {
  const CourierScreen({super.key});

  @override
  State<CourierScreen> createState() => _CourierScreenState();
}

class _CourierScreenState extends State<CourierScreen> {
  StreamSubscription<Position>? _locationSubscription;
  Timer? _storeShiftWatcherTimer;
  bool _isLoadingSession = true;
  final Set<String> _updatingOrderIds = {};
  final Set<String> _pickedUpWassalliOrderIds = {};

  String? _lastSyncedCourierKey;
  bool? _lastSyncedBusyState;
  bool? _lastSyncedActiveState;
  bool _availabilitySyncScheduled = false;

  bool _isCheckedInToday = false;
  bool _isUpdatingAttendance = false;
  bool _isEvaluatingAttendance = false;

  String get _todayKey {
    final now = DateTime.now().toUtc().add(const Duration(hours: 3));
    final m = now.month.toString().padLeft(2, '0');
    final d = now.day.toString().padLeft(2, '0');
    return '${now.year}-$m-$d';
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _verifyAndRestoreCourierSession();
    });

    _storeShiftWatcherTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (!mounted) return;
      final appState = Provider.of<AppState>(context, listen: false);
      final courier = appState.currentCourier;
      if (courier != null) {
        unawaited(_evaluateDailyAttendance(appState, courier));
      }
    });
  }

  void _applyCourierNotificationContext(Map<String, dynamic> courier) {
    final courierId = (courier['id'] ?? '').toString().trim();
    final courierName =
        (courier['name'] ?? courier['full_name'] ?? '').toString().trim();
    final phone = (courier['phone'] ?? '').toString().trim();

    NotificationService.setActiveContext(
      phone: phone.isNotEmpty ? phone : null,
      role: 'courier',
      recipientId: courierId.isNotEmpty ? courierId : null,
      courierId: courierId.isNotEmpty ? courierId : null,
      courierName: courierName.isNotEmpty ? courierName : null,
      isAdmin: false,
    );
    unawaited(NotificationService.requestPermissionAndFetchToken());
  }

  bool _isSameCourier(Map? a, Map? b) {
    if (a == null || b == null) return false;
    final idA = (a['id'] ?? '').toString().trim().toLowerCase();
    final idB = (b['id'] ?? '').toString().trim().toLowerCase();
    if (idA.isNotEmpty && idB.isNotEmpty) return idA == idB;

    final nameA =
        (a['name'] ?? a['full_name'] ?? '').toString().trim().toLowerCase();
    final nameB =
        (b['name'] ?? b['full_name'] ?? '').toString().trim().toLowerCase();
    return nameA.isNotEmpty && nameB.isNotEmpty && nameA == nameB;
  }

  bool _isOrderAssignedToCourier(Map order, Map<String, dynamic> courier) {
    final assigned =
        (order['assigned_courier'] ?? '').toString().trim().toLowerCase();
    final assignedId =
        (order['courier_id'] ?? '').toString().trim().toLowerCase();
    if (assigned.isEmpty && assignedId.isEmpty) return false;

    final cId = (courier['id'] ?? '').toString().trim().toLowerCase();
    final cName = (courier['name'] ?? courier['full_name'] ?? '')
        .toString()
        .trim()
        .toLowerCase();

    return (cId.isNotEmpty && (assigned == cId || assignedId == cId)) ||
        (cName.isNotEmpty && (assigned == cName || assignedId == cName));
  }

  Map<String, dynamic> _resolveLatestCourier(
    AppState appState,
    Map<String, dynamic> courier,
  ) {
    Map<String, dynamic> latest = Map<String, dynamic>.from(courier);
    for (final raw in appState.couriers) {
      if (raw is Map && _isSameCourier(raw, courier)) {
        latest = {
          ...latest,
          ...Map<String, dynamic>.from(raw),
        };
        break;
      }
    }
    return latest;
  }

  String _computeCourierStatusLabel({
    required bool activeToday,
    required bool isBusy,
  }) {
    if (!activeToday) return 'غير مداوم';
    return isBusy ? 'مشغول' : 'متاح';
  }

  Future<void> _verifyAndRestoreCourierSession() async {
    try {
      final appState = Provider.of<AppState>(context, listen: false);
      unawaited(appState.fetchCourierAverages());

      if (appState.currentCourier != null) {
        final courierMap = Map<String, dynamic>.from(appState.currentCourier!);
        _applyCourierNotificationContext(courierMap);
        final courierId =
            (courierMap['id'] ?? courierMap['name'] ?? '').toString().trim();
        if (courierId.isNotEmpty) {
          unawaited(_startLiveLocationUpdates(courierId));
        }
        if (appState.orders.isEmpty) {
          unawaited(appState.fetchOrders());
        }
        await _evaluateDailyAttendance(appState, courierMap);
        if (mounted) setState(() => _isLoadingSession = false);
        return;
      }

      final prefs = await SharedPreferences.getInstance();
      final savedCourierJson = prefs.getString('saved_courier_session');

      if (savedCourierJson != null && savedCourierJson.isNotEmpty) {
        final courierData =
            Map<String, dynamic>.from(jsonDecode(savedCourierJson) as Map);
        appState.currentCourier = courierData;
        _applyCourierNotificationContext(courierData);
        final courierId =
            (courierData['id'] ?? courierData['name'] ?? '').toString().trim();
        if (courierId.isNotEmpty) {
          unawaited(_startLiveLocationUpdates(courierId));
        }
        if (appState.orders.isEmpty) {
          unawaited(appState.fetchOrders());
        }
        await _evaluateDailyAttendance(appState, courierData);
        if (mounted) setState(() => _isLoadingSession = false);
        return;
      }

      final currentPhone = appState.userProfile?['phone']?.toString() ?? '';
      if (currentPhone.isEmpty) {
        _kickOutUnauthorizedUser('جلسة غير صالحة، يرجى تسجيل الدخول مجدداً ⚠️');
        return;
      }

      var cleanPhone = currentPhone.replaceAll(RegExp(r'\s+'), '');
      if (cleanPhone.startsWith('+967')) cleanPhone = cleanPhone.substring(4);
      if (cleanPhone.startsWith('0')) cleanPhone = cleanPhone.substring(1);
      if (cleanPhone.startsWith('967')) cleanPhone = cleanPhone.substring(3);
      final formattedPhone = '+967$cleanPhone';

      final courierRes = await Supabase.instance.client
          .from('couriers')
          .select()
          .or('phone.eq.$cleanPhone,phone.eq.$formattedPhone')
          .maybeSingle();

      if (!mounted) return;

      if (courierRes == null) {
        _kickOutUnauthorizedUser(
            'عذراً، لا تمتلك صلاحيات مندوب توصيل للوصول إلى هذه اللوحة 🚫');
      } else {
        final courierMap = Map<String, dynamic>.from(courierRes);
        appState.currentCourier = courierMap;
        _applyCourierNotificationContext(courierMap);
        await prefs.setString('saved_courier_session', jsonEncode(courierMap));

        final courierId =
            (courierMap['id'] ?? courierMap['name'] ?? '').toString().trim();
        if (courierId.isNotEmpty) {
          unawaited(_startLiveLocationUpdates(courierId));
        }
        if (appState.orders.isEmpty) {
          unawaited(appState.fetchOrders());
        }
        await _evaluateDailyAttendance(appState, courierMap);
        if (mounted) setState(() => _isLoadingSession = false);
      }
    } catch (e) {
      debugPrint('❌ خطأ في التحقق الأمني للمندوب: $e');
      if (mounted) setState(() => _isLoadingSession = false);
    }
  }

  void _kickOutUnauthorizedUser(String message) {
    if (!mounted) return;
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (context) => const HomeScreen()),
      (route) => false,
    );
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: Colors.red),
    );
  }

  @override
  void dispose() {
    _storeShiftWatcherTimer?.cancel();
    _locationSubscription?.cancel();
    super.dispose();
  }

  bool _isStoreCurrentlyOpen(AppState appState) {
    return appState.isStoreOpen ||
        OrderTimeHelper.isWithinStoreHours(
          appState.startHour,
          appState.endHour,
        );
  }

  Future<void> _evaluateDailyAttendance(
    AppState appState,
    Map<String, dynamic> courier,
  ) async {
    if (!mounted || _isEvaluatingAttendance || _isUpdatingAttendance) return;
    _isEvaluatingAttendance = true;

    try {
      final isStoreOpen = _isStoreCurrentlyOpen(appState);
      final latestCourier = _resolveLatestCourier(appState, courier);

      final attendanceDate = (latestCourier['attendance_date'] ??
              latestCourier['last_active_date'] ??
              latestCourier['active_date'] ??
              '')
          .toString()
          .trim();
      final isSameDay =
          attendanceDate.isNotEmpty && attendanceDate.startsWith(_todayKey);
      final hasDbAttendanceFlag = latestCourier['is_present_today'] == true ||
          latestCourier['is_available_today'] == true ||
          latestCourier['is_checked_in'] == true ||
          latestCourier['is_online'] == true;

      final shouldBeCheckedIn = isStoreOpen && isSameDay && hasDbAttendanceFlag;

      if (!shouldBeCheckedIn && hasDbAttendanceFlag) {
        await _persistDailyAttendance(
          appState,
          latestCourier,
          turnOn: false,
          silent: true,
        );
      }

      if (mounted && _isCheckedInToday != shouldBeCheckedIn) {
        setState(() {
          _isCheckedInToday = shouldBeCheckedIn;
          _lastSyncedActiveState = null;
        });
      }
    } finally {
      _isEvaluatingAttendance = false;
    }
  }

  Future<void> _syncCourierStateToBackendAndMemory(
    AppState appState,
    Map<String, dynamic> courier, {
    required bool activeToday,
    required bool isBusy,
    bool persistToDb = true,
    bool silent = false,
  }) async {
    final statusLabel = _computeCourierStatusLabel(
      activeToday: activeToday,
      isBusy: isBusy,
    );

    final payload = <String, dynamic>{
      'is_present_today': activeToday,
      'is_available_today': activeToday,
      'is_checked_in': activeToday,
      'is_online': activeToday,
      'is_available': activeToday && !isBusy,
      'attendance_date': activeToday ? _todayKey : null,
      'last_active_date': activeToday ? _todayKey : null,
      'status': statusLabel,
    };

    courier.addAll(payload);
    if (appState.currentCourier != null &&
        _isSameCourier(appState.currentCourier, courier)) {
      appState.currentCourier!.addAll(payload);
    }

    for (final raw in appState.couriers) {
      if (raw is Map && _isSameCourier(raw, courier)) {
        raw.addAll(payload);
      }
    }

    if (appState.currentCourier != null) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          'saved_courier_session',
          jsonEncode(appState.currentCourier),
        );
      } catch (_) {}
    }

    if (!persistToDb) return;

    try {
      final courierId = courier['id'];
      final courierName = (courier['name'] ?? '').toString().trim();

      if (courierId != null && courierId.toString().trim().isNotEmpty) {
        await Supabase.instance.client
            .from('couriers')
            .update(payload)
            .eq('id', courierId);
      } else if (courierName.isNotEmpty) {
        await Supabase.instance.client
            .from('couriers')
            .update(payload)
            .eq('name', courierName);
      }
    } catch (e) {
      if (!silent) rethrow;
      debugPrint('⚠️ تعذر مزامنة حالة المندوب مع قاعدة البيانات: $e');
    }
  }

  Future<void> _persistDailyAttendance(
    AppState appState,
    Map<String, dynamic> courier, {
    required bool turnOn,
    bool silent = false,
  }) async {
    final myOrders = appState.orders
        .where((o) => o is Map && _isOrderAssignedToCourier(o, courier))
        .toList();
    final isBusy = _isCourierBusyFromOrders(myOrders);

    await _syncCourierStateToBackendAndMemory(
      appState,
      courier,
      activeToday: turnOn,
      isBusy: isBusy,
      persistToDb: true,
      silent: silent,
    );

    _lastSyncedCourierKey =
        (courier['id'] ?? courier['name'] ?? '').toString().trim();
    _lastSyncedBusyState = isBusy;
    _lastSyncedActiveState = turnOn;
  }

  Future<void> _toggleDailyAttendance(
    AppState appState,
    Map<String, dynamic> courier,
    bool turnOn,
  ) async {
    final isStoreOpen = _isStoreCurrentlyOpen(appState);

    if (turnOn && !isStoreOpen) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
              'المتجر خارج أوقات العمل حالياً (${appState.startHour}:00 - ${appState.endHour}:00)؛ لا يمكن تفعيل الحضور قبل الفتح ⏰'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    setState(() => _isUpdatingAttendance = true);
    try {
      await _persistDailyAttendance(
        appState,
        courier,
        turnOn: turnOn,
        silent: false,
      );
      if (!mounted) return;
      setState(() => _isCheckedInToday = turnOn);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(turnOn
              ? 'تم تسجيل حضورك لليوم ($_todayKey) بنجاح ✅'
              : 'تم إنهاء حالة الدوام اليومي 🛑'),
          backgroundColor: turnOn ? Colors.green[700] : Colors.grey[800],
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('تعذر تحديث حالة الحضور: $e'),
          backgroundColor: Colors.redAccent,
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _isUpdatingAttendance = false);
      }
    }
  }

  Widget _buildDailyAttendanceCard(
    AppState appState,
    Map<String, dynamic> courier,
    bool isBusy,
  ) {
    final isStoreOpen = _isStoreCurrentlyOpen(appState);
    final effectiveActive = _isCheckedInToday && isStoreOpen;

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E1E),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: effectiveActive
              ? Colors.greenAccent.withValues(alpha: 0.55)
              : Colors.amber.withValues(alpha: 0.45),
          width: 1.4,
        ),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(9),
            decoration: BoxDecoration(
              color: effectiveActive
                  ? Colors.green.withValues(alpha: 0.18)
                  : Colors.amber.withValues(alpha: 0.14),
              shape: BoxShape.circle,
            ),
            child: Icon(
              effectiveActive ? Icons.verified_user : Icons.schedule,
              color: effectiveActive ? Colors.greenAccent : Colors.amber,
              size: 22,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  effectiveActive
                      ? 'حضور اليوم مفعّل ($_todayKey) — ${isBusy ? 'مشغول بطلب' : 'متاح للطلبات'}'
                      : 'غير مداوم اليوم — فعّل حضورك لليوم',
                  style: TextStyle(
                    color: effectiveActive ? Colors.greenAccent : Colors.amber,
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  !isStoreOpen
                      ? 'أوقات عمل المتجر (${appState.startHour}:00 - ${appState.endHour}:00)؛ يُغلق الدوام تلقائياً بعد إغلاق المتجر.'
                      : 'يُفعّل الدوام لليوم الحالي فقط ويُغلق تلقائياً بعد إغلاق المتجر أو مع بداية يوم جديد.',
                  style: const TextStyle(color: Colors.white70, fontSize: 11),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          _isUpdatingAttendance
              ? const SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.amber,
                  ),
                )
              : Switch(
                  value: effectiveActive,
                  activeThumbColor: Colors.greenAccent,
                  onChanged: (val) =>
                      _toggleDailyAttendance(appState, courier, val),
                ),
        ],
      ),
    );
  }

  Future<void> _startLiveLocationUpdates(String courierId) async {
    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) return;

    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
      if (permission == LocationPermission.denied) return;
    }
    if (permission == LocationPermission.deniedForever) return;

    await _locationSubscription?.cancel();

    const locationSettings = LocationSettings(
      accuracy: LocationAccuracy.bestForNavigation,
      distanceFilter: 15,
    );

    DateTime? lastUploadAt;
    _locationSubscription =
        Geolocator.getPositionStream(locationSettings: locationSettings)
            .listen((Position position) async {
      final now = DateTime.now();
      if (lastUploadAt != null && now.difference(lastUploadAt!).inSeconds < 6) {
        return;
      }
      lastUploadAt = now;
      try {
        await Supabase.instance.client.from('courier_locations').upsert({
          'courier_id': courierId,
          'latitude': position.latitude,
          'longitude': position.longitude,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        }, onConflict: 'courier_id');
      } catch (e) {
        debugPrint('⚠️ خطأ في رفع الموقع اللحظي: $e');
      }
    });
  }

  bool _isCourierBusyFromOrders(List myOrders) {
    return myOrders.any((o) {
      if (o is! Map) return false;
      final status = o['status']?.toString().trim() ?? '';
      return status == 'acceptedByCourier' ||
          status == 'finalPricingApproved' ||
          status == 'final_pricing_approved' ||
          status == 'onTheWay' ||
          status == 'arrivedToCustomer' ||
          status == 'arrived';
    });
  }

  void _scheduleAvailabilitySync(
    AppState appState,
    Map<String, dynamic> courier,
    bool isBusy,
  ) {
    final courierKey =
        (courier['id'] ?? courier['name'] ?? '').toString().trim();
    if (courierKey.isEmpty) return;

    final isStoreOpen = _isStoreCurrentlyOpen(appState);
    final activeToday = _isCheckedInToday && isStoreOpen;

    if (_lastSyncedCourierKey == courierKey &&
        _lastSyncedBusyState == isBusy &&
        _lastSyncedActiveState == activeToday) {
      return;
    }
    if (_availabilitySyncScheduled) return;
    _availabilitySyncScheduled = true;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _availabilitySyncScheduled = false;
      if (!mounted) return;
      _syncCourierAvailabilityState(appState, courier, isBusy);
    });
  }

  void _syncCourierAvailabilityState(
    AppState appState,
    Map<String, dynamic> courier,
    bool isBusy,
  ) {
    final courierKey =
        (courier['id'] ?? courier['name'] ?? '').toString().trim();
    if (courierKey.isEmpty) return;

    final isStoreOpen = _isStoreCurrentlyOpen(appState);
    final activeToday = _isCheckedInToday && isStoreOpen;

    if (_lastSyncedCourierKey == courierKey &&
        _lastSyncedBusyState == isBusy &&
        _lastSyncedActiveState == activeToday) {
      return;
    }

    _lastSyncedCourierKey = courierKey;
    _lastSyncedBusyState = isBusy;
    _lastSyncedActiveState = activeToday;

    unawaited(
      _syncCourierStateToBackendAndMemory(
        appState,
        courier,
        activeToday: activeToday,
        isBusy: isBusy,
        persistToDb: true,
        silent: true,
      ),
    );
  }

  void _openChatPickerForOrder(BuildContext context, String orderId) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ChatScreen(
          orderId: orderId,
          userRole: 'courier',
          targetChat: 'unified_order_chat',
        ),
      ),
    );
  }

  Future<void> _openMap(
    String address, {
    Map<String, double>? explicitCoords,
    bool preferPinSearch = false,
  }) async {
    final appState = Provider.of<AppState>(context, listen: false);
    final coords =
        explicitCoords ?? appState.extractCoordinatesFromAddress(address);

    if (coords != null) {
      final lat = coords['latitude']!;
      final lng = coords['longitude']!;
      final coordStr = '$lat,$lng';

      final Uri primaryUri = preferPinSearch
          ? Uri.parse(
              'https://www.google.com/maps/search/?api=1&query=$coordStr')
          : Uri.parse(
              'https://www.google.com/maps/dir/?api=1&destination=$coordStr&travelmode=driving');

      if (await canLaunchUrl(primaryUri)) {
        await launchUrl(primaryUri, mode: LaunchMode.externalApplication);
        return;
      }

      final fallbackSearchUri = Uri.parse(
          'https://www.google.com/maps/search/?api=1&query=$coordStr');
      if (await canLaunchUrl(fallbackSearchUri)) {
        await launchUrl(fallbackSearchUri, mode: LaunchMode.externalApplication);
        return;
      }

      final geoUri = Uri.parse('geo:$coordStr?q=$coordStr');
      if (await canLaunchUrl(geoUri)) {
        await launchUrl(geoUri, mode: LaunchMode.externalApplication);
        return;
      }
    }

    // لا توجد إحداثيات دقيقة: سيبحث خرائط جوجل بالاسم وقد يختار مكاناً مشابهاً
    // في الاسم فقط (وهذا سبب ظهور وجهة مختلفة). ننبّه المندوب ليتأكد من العميل.
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
              'تنبيه: هذا الطلب بلا إحداثيات دقيقة، الخريطة ستبحث بالاسم وقد يكون الموقع تقريبياً. تأكد من العميل عبر المحادثة ⚠️'),
          duration: Duration(seconds: 5),
        ),
      );
    }
    final cleanText = address
        .replaceAll(RegExp(r'\([^\)]*\)'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final query =
        Uri.encodeComponent(cleanText.isNotEmpty ? cleanText : 'Taiz, Yemen');
    final googleMapsUrl = preferPinSearch
        ? Uri.parse('https://www.google.com/maps/search/?api=1&query=$query')
        : Uri.parse(
            'https://www.google.com/maps/dir/?api=1&destination=$query');

    if (await canLaunchUrl(googleMapsUrl)) {
      await launchUrl(googleMapsUrl, mode: LaunchMode.externalApplication);
    } else if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تعذر فتح الخريطة حالياً ❌')),
      );
    }
  }

  void _handleCourierNotificationTap(
      BuildContext context, Map<String, dynamic> notification) {
    final additionalData = notification['additionalData'];
    final orderId = notification['order_id']?.toString() ??
        notification['related_id']?.toString() ??
        (additionalData is Map ? additionalData['order_id']?.toString() : null) ??
        _extractOrderIdFromText(
            '${notification['title'] ?? ''} ${notification['body'] ?? notification['message'] ?? ''}');

    if (orderId != null && orderId.isNotEmpty) {
      Navigator.push(
        context,
        PageRouteBuilder(
          pageBuilder: (context, animation, secondaryAnimation) =>
              OrderTrackingScreen(orderIdParam: orderId),
          transitionsBuilder: (context, animation, secondaryAnimation, child) {
            return FadeTransition(opacity: animation, child: child);
          },
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('هذا الإشعار غير مرتبط برقم طلب معين 📭')),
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

  Future<void> _changeOrderStatus(
    BuildContext context,
    AppState appState,
    String orderId,
    String nextStatus,
  ) async {
    if (_updatingOrderIds.contains(orderId)) return;
    setState(() => _updatingOrderIds.add(orderId));
    try {
      await appState.updateOrderStatus(orderId, nextStatus);
      _lastSyncedBusyState = null;
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(e.toString().replaceAll('Exception: ', '')),
          backgroundColor: Colors.redAccent,
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _updatingOrderIds.remove(orderId));
      }
    }
  }

  bool _hasUnpricedItems(AppState appState, Map order) {
    if (_isWassalliServiceOrder(order)) return false;
    return appState.orderHasUnpricedItems(order);
  }

  bool _isFinalPricingApprovedStatus(String status) {
    return status == 'finalPricingApproved' ||
        status == 'final_pricing_approved';
  }

  bool _needsProductsPricing(
    AppState appState,
    Map order,
    double currentProductsPrice,
  ) {
    if (_isWassalliServiceOrder(order)) return false;
    final status = order['status']?.toString().trim() ?? '';

    const blockedStatuses = {
      'delivered',
      'cancelled',
      'cancelledByCustomer',
      'rejectedByCourier',
      'rejected',
      'pricingSentToCustomer',
      'pricing_sent_to_customer',
      'finalPricingSentToCustomer',
      'final_pricing_sent_to_customer',
      'finalPricingApproved',
      'final_pricing_approved',
      'onTheWay',
      'on_the_way',
      'arrivedToCustomer',
      'arrived',
    };
    if (blockedStatuses.contains(status)) return false;

    if (status == 'waitingPricing' ||
        status == 'waiting_for_pricing' ||
        status == 'pendingPricing') {
      return true;
    }

    if (_hasUnpricedItems(appState, order)) {
      return true;
    }

    return false;
  }

  Future<void> _showProductsPricingDialog(
    BuildContext context,
    AppState appState,
    Map order,
    String orderId,
    double deliveryFee,
    double existingFixedProductsPrice,
  ) async {
    final priceController = TextEditingController();
    final itemsDesc =
        (order['items_description'] ?? order['items_desc'] ?? '').toString();
    final hasExistingFixedPrice = existingFixedProductsPrice > 0;
    final orderLabel = formatUnifiedOrderCode(orderId, isAdmin: false);

    try {
      await showDialog(
        context: context,
        barrierDismissible: false,
        builder: (dialogCtx) {
          return StatefulBuilder(
            builder: (ctx, setDialogState) {
              final enteredVariablePrice =
                  double.tryParse(priceController.text.trim()) ?? 0.0;
              final totalProductsPrice =
                  existingFixedProductsPrice + enteredVariablePrice;
              final calculatedGrandTotal = totalProductsPrice + deliveryFee;

              return Directionality(
                textDirection: TextDirection.rtl,
                child: AlertDialog(
                  backgroundColor: const Color(0xFF1E1E1E),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                    side: BorderSide(color: Colors.amber.withValues(alpha: 0.5)),
                  ),
                  title: Row(
                    children: [
                      const Icon(Icons.price_change, color: Colors.amber),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          hasExistingFixedPrice
                              ? 'تسعير الأصناف الإضافية للطلب $orderLabel'
                              : 'تسعير منتجات طلب $orderLabel',
                          style: const TextStyle(
                            color: Colors.amber,
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  content: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (itemsDesc.isNotEmpty) ...[
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: Colors.black26,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              'الطلبات: $itemsDesc',
                              style: const TextStyle(
                                  color: Colors.white70, fontSize: 12.5),
                            ),
                          ),
                          const SizedBox(height: 12),
                        ],
                        Text(
                          hasExistingFixedPrice
                              ? 'أدخل سعر الأصناف غير المسعّرة فقط (ر.ي) وسيتم جمعها تلقائياً مع الطلبات المسعّرة مسبقاً:'
                              : 'أدخل إجمالي سعر المنتجات بعد الاستعلام من المحل (ر.ي):',
                          style:
                              const TextStyle(color: Colors.white, fontSize: 13),
                        ),
                        const SizedBox(height: 8),
                        TextField(
                          controller: priceController,
                          keyboardType: const TextInputType.numberWithOptions(
                              decimal: true),
                          autofocus: true,
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 16,
                              fontWeight: FontWeight.bold),
                          decoration: InputDecoration(
                            hintText: 'مثال: 3500',
                            hintStyle: const TextStyle(color: Colors.grey),
                            prefixIcon: const Icon(Icons.shopping_cart,
                                color: Colors.amber),
                            suffixText: 'ر.ي',
                            suffixStyle: const TextStyle(color: Colors.amber),
                            filled: true,
                            fillColor: const Color(0xFF121212),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(10),
                              borderSide: const BorderSide(color: Colors.amber),
                            ),
                          ),
                          onChanged: (_) => setDialogState(() {}),
                        ),
                        const SizedBox(height: 12),
                        Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: Colors.black26,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: Colors.white12),
                          ),
                          child: Column(
                            children: [
                              if (hasExistingFixedPrice) ...[
                                Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    const Text('الطلبات المسعّرة مسبقاً:',
                                        style: TextStyle(
                                            color: Colors.white70,
                                            fontSize: 12.5)),
                                    Text(
                                        '${existingFixedProductsPrice.toStringAsFixed(0)} ر.ي',
                                        style: const TextStyle(
                                            color: Colors.white,
                                            fontWeight: FontWeight.bold)),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    const Text('سعر الأصناف غير المسعّرة:',
                                        style: TextStyle(
                                            color: Colors.orangeAccent,
                                            fontSize: 12.5)),
                                    Text(
                                        '${enteredVariablePrice.toStringAsFixed(0)} ر.ي',
                                        style: const TextStyle(
                                            color: Colors.orangeAccent,
                                            fontWeight: FontWeight.bold)),
                                  ],
                                ),
                                const SizedBox(height: 4),
                              ],
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  const Text('إجمالي سعر المنتجات:',
                                      style: TextStyle(
                                          color: Colors.white70,
                                          fontSize: 12.5)),
                                  Text(
                                      '${totalProductsPrice.toStringAsFixed(0)} ر.ي',
                                      style: const TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.bold)),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  const Text('رسوم التوصيل:',
                                      style: TextStyle(
                                          color: Colors.white70,
                                          fontSize: 12.5)),
                                  Text('${deliveryFee.toStringAsFixed(0)} ر.ي',
                                      style: const TextStyle(
                                          color: Colors.amber,
                                          fontWeight: FontWeight.bold)),
                                ],
                              ),
                              const Divider(color: Colors.white12, height: 12),
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  const Text('الإجمالي النهائي للعميل:',
                                      style: TextStyle(
                                          color: Colors.greenAccent,
                                          fontSize: 13,
                                          fontWeight: FontWeight.bold)),
                                  Text(
                                      '${calculatedGrandTotal.toStringAsFixed(0)} ر.ي',
                                      style: const TextStyle(
                                          color: Colors.greenAccent,
                                          fontSize: 14,
                                          fontWeight: FontWeight.bold)),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(dialogCtx),
                      child: const Text('إلغاء',
                          style: TextStyle(color: Colors.grey)),
                    ),
                    ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.amber,
                        foregroundColor: Colors.black,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      icon: const Icon(Icons.send_rounded, size: 18),
                      label: const Text(
                        'إرسال السعر للعميل',
                        style: TextStyle(fontWeight: FontWeight.bold),
                      ),
                      onPressed: () async {
                        final variablePrice =
                            double.tryParse(priceController.text.trim());
                        if (variablePrice == null || variablePrice <= 0) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                  'يرجى إدخال سعر صحيح للمنتجات أولاً ⚠️'),
                              backgroundColor: Colors.redAccent,
                            ),
                          );
                          return;
                        }

                        Navigator.pop(dialogCtx);
                        await _submitProductsPricing(
                          context,
                          appState,
                          orderId,
                          variablePrice,
                          existingFixedProductsPrice,
                        );
                      },
                    ),
                  ],
                ),
              );
            },
          );
        },
      );
    } finally {
      priceController.dispose();
    }
  }

  Future<void> _submitProductsPricing(
    BuildContext context,
    AppState appState,
    String orderId,
    double variableProductsPrice,
    double existingFixedProductsPrice,
  ) async {
    if (_updatingOrderIds.contains(orderId)) return;
    setState(() => _updatingOrderIds.add(orderId));

    try {
      await appState.courierSubmitProductsPrice(
        orderId,
        variableProductsPrice,
        fixedProductsPrice: existingFixedProductsPrice,
      );
      _lastSyncedBusyState = null;

      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
              'تم إرسال السعر النهائي للمنتجات والتوصيل للعميل بانتظار موافقته ✅'),
          backgroundColor: Colors.green,
        ),
      );
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
              'تعذر إرسال التسعيرة: ${e.toString().replaceAll('Exception: ', '')}'),
          backgroundColor: Colors.redAccent,
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _updatingOrderIds.remove(orderId));
      }
    }
  }

  Widget _buildNetworkStatusBar(AppState appState) {
    if (appState.isConnectedToInternet) {
      return const SizedBox.shrink();
    }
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
            'تنبيه: انقطع الاتصال بالإنترنت! يرجى التحقق من الشبكة ⚠️',
            style: TextStyle(
                color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
          ),
        ],
      ),
    );
  }

  String _cleanAddressDisplay(String rawAddress) {
    final trimmed = rawAddress.trim();
    if (trimmed.isEmpty) return 'غير محدد';
    final cleaned = trimmed
        .replaceAll(RegExp(r'\(الإحداثيات:.*?\)'), '')
        .replaceAll(
            RegExp(r'\(\s*[+-]?\d+(?:\.\d+)?\s*,\s*[+-]?\d+(?:\.\d+)?\s*\)'),
            '')
        .replaceAll(RegExp(r'\s+-\s*$'), '')
        .trim();
    return cleaned.isNotEmpty ? cleaned : 'غير محدد';
  }

  String _classifySectionKind(String rawSectionTitle) {
    final lower = rawSectionTitle.toLowerCase();
    if (lower.contains('حلو') ||
        lower.contains('كيك') ||
        lower.contains('معجن') ||
        lower.contains('sweet')) {
      return 'sweets';
    }
    if (lower.contains('مطعم') ||
        lower.contains('مشاو') ||
        lower.contains('بروست') ||
        lower.contains('وجب') ||
        lower.contains('restaurant')) {
      return 'restaurant';
    }
    return 'store';
  }

  IconData _sectionIcon(String kind) {
    switch (kind) {
      case 'sweets':
        return Icons.cake_rounded;
      case 'restaurant':
        return Icons.restaurant_rounded;
      default:
        return Icons.storefront_rounded;
    }
  }

  List<_CourierOrderSectionGroup> _parseOrderSections(Map order) {
    final raw = OrderTextUtils.normalizeItemsDescription((order[
                'items_description'] ??
            order['items_desc'] ??
            order['itemsDesc'] ??
            '')
        .toString());
    if (raw.isEmpty) return const [];

    // اسم المطعم المحفوظ في الطلب يُستخدم عند غياب وسم المطعم داخل الصنف.
    final String orderStoreName =
        (order['restaurant_name'] ?? '').toString().trim();
    final String defaultSectionName = (orderStoreName.isNotEmpty &&
            orderStoreName != 'طلب خاص' &&
            orderStoreName != 'المطعم')
        ? orderStoreName
        : 'الأصناف المطلوبة';

    // إصلاح: كان الوصف يُقصّ عند أول " — " فتضيع تفاصيل الصنف (الوصف: ...)
    // وكل الأصناف التي بعده في الطلبات غير المسعّرة. الآن نقسّم الأصناف أولاً
    // (الفاصل " / " بين الأصناف) ثم نعالج تفاصيل كل صنف على حدة.
    final List<String> tokens = raw
        .split(RegExp(r'\s+/\s+|\n+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();

    final Map<String, List<_CourierOrderLineItem>> grouped = {};
    final Map<String, String> kindsBySection = {};
    final List<String> sectionOrder = [];

    for (var token in tokens) {
      String sectionName = defaultSectionName;

      // تفاصيل الصنف التي كتبها العميل: "... — الوصف: ... (السعر يحدد لاحقاً ...) x1"
      String itemDetails = '';
      final detailsMatch = RegExp(
        r'\s+—\s+الوصف\s*:\s*(.*?)(?=\s*\(\s*(?:السعر\s*)?يحدد|\s+[x×X]\s*\d|\s*$)',
        dotAll: true,
      ).firstMatch(token);
      if (detailsMatch != null) {
        itemDetails = (detailsMatch.group(1) ?? '').trim();
        token = token.replaceRange(detailsMatch.start, detailsMatch.end, '');
      }
      // أي " — ملاحظة" قديمة في آخر الصنف تُهمل كما كان سابقاً.
      token = token.split(' — ').first.trim();

      final bracketMatch = RegExp(r'\[([^\]]+)\]').firstMatch(token);
      if (bracketMatch != null) {
        final inside = (bracketMatch.group(1) ?? '').trim();
        if (inside.isNotEmpty && inside != 'طلب خاص') {
          sectionName = inside;
        }
        token = token.replaceAll(RegExp(r'\[[^\]]+\]\s*'), '').trim();
      } else {
        final storeMatch = RegExp(
          r'^(مطعم\s+[^:\-–—(]+|قسم\s+[^:\-–—(]+|حلويات\s+[^:\-–—(]+)\s*[:\-–—]\s*(.+)$',
        ).firstMatch(token);
        if (storeMatch != null) {
          sectionName = (storeMatch.group(1) ?? sectionName).trim();
          token = (storeMatch.group(2) ?? token).trim();
        }
      }

      if (token.isEmpty) continue;

      String qtyText = '1';
      String working = token;

      final xMatch = RegExp(
        r'(?:\(|×|x|X)\s*(\d+(?:\.\d+)?)\s*\)?',
      ).firstMatch(working);
      if (xMatch != null) {
        qtyText = (xMatch.group(1) ?? '1').trim();
        working = working
            .replaceAll(
              RegExp(r'\s*(?:\(|×|x|X)\s*\d+(?:\.\d+)?\s*\)?'),
              ' ',
            )
            .trim();
      } else {
        final leadQtyMatch = RegExp(r'^(\d+(?:\.\d+)?)\s*[-–—]\s*(.+)$')
            .firstMatch(working);
        if (leadQtyMatch != null) {
          qtyText = (leadQtyMatch.group(1) ?? '1').trim();
          working = (leadQtyMatch.group(2) ?? working).trim();
        }
      }

      String priceText = '';
      final isVariable = working.contains('يحدد') ||
          working.contains('متغير') ||
          raw.contains('السعر يحدد لاحقاً من المندوب');

      final priceMatch = RegExp(
        r'\(\s*([0-9][0-9,\.]*\s*(?:ر\.ي|ريال)?)\s*\)',
      ).allMatches(working).toList();
      if (priceMatch.isNotEmpty) {
        final lastPrice = priceMatch.last;
        priceText = (lastPrice.group(1) ?? '').trim();
        working =
            working.replaceRange(lastPrice.start, lastPrice.end, '').trim();
      }

      working = working
          .replaceAll(
              RegExp(
                  r'\(?\s*(?:السعر\s*)?يحدده?\s*(?:لاحقاً\s*)?(?:من\s*)?المندوب\s*\)?'),
              '')
          .replaceAll(RegExp(r'\s+'), ' ')
          .replaceAll(RegExp(r'^[-–—/,\s]+|[-–—/,\s]+$'), '')
          .trim();

      if (working.isEmpty) continue;

      if (priceText.isEmpty && isVariable) {
        priceText = 'يحدده المندوب';
      }

      if (!grouped.containsKey(sectionName)) {
        grouped[sectionName] = [];
        kindsBySection[sectionName] = _classifySectionKind(sectionName);
        sectionOrder.add(sectionName);
      }

      grouped[sectionName]!.add(
        _CourierOrderLineItem(
          name: itemDetails.isNotEmpty ? '$working\n📝 $itemDetails' : working,
          quantityText: qtyText,
          priceText: priceText,
        ),
      );
    }

    return sectionOrder
        .map(
          (sec) => _CourierOrderSectionGroup(
            sectionTitle: sec,
            sectionKind: kindsBySection[sec] ?? 'store',
            items: grouped[sec] ?? const [],
          ),
        )
        .where((g) => g.items.isNotEmpty)
        .toList();
  }

  Widget _buildStructuredCourierItemsView(Map order) {
    final sections = _parseOrderSections(order);
    if (sections.isEmpty) {
      return const Text(
        'بدون وصف',
        style: TextStyle(color: Colors.amberAccent, fontSize: 12),
      );
    }

    int serial = 1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '🛒 تفاصيل الطلب:',
          style: TextStyle(
              color: Colors.amberAccent,
              fontSize: 12,
              fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 6),
        ...sections.map((group) {
          final accent = group.sectionKind == 'restaurant'
              ? Colors.orangeAccent
              : (group.sectionKind == 'sweets'
                  ? Colors.pinkAccent
                  : Colors.amber);
          return Container(
            width: double.infinity,
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.25),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: accent.withValues(alpha: 0.35)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(_sectionIcon(group.sectionKind),
                        color: accent, size: 15),
                    const SizedBox(width: 5),
                    Expanded(
                      child: Text(
                        group.sectionTitle,
                        style: TextStyle(
                          color: accent,
                          fontSize: 11.5,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    Text(
                      '${group.items.length} صنف',
                      style: TextStyle(color: accent, fontSize: 10.5),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                ...group.items.map((item) {
                  final idx = serial++;
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(
                      children: [
                        Container(
                          width: 20,
                          height: 20,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: Colors.amber.withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Text(
                            '$idx',
                            style: const TextStyle(
                              color: Colors.amber,
                              fontSize: 10.5,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            item.name,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          'الكمية: ${item.quantityText}',
                          style: const TextStyle(
                            color: Colors.amberAccent,
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        if (item.priceText.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Text(
                            item.priceText,
                            style: TextStyle(
                              color: item.priceText.contains('مندوب')
                                  ? Colors.orangeAccent
                                  : Colors.greenAccent,
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ],
                    ),
                  );
                }),
              ],
            ),
          );
        }),
      ],
    );
  }

  bool _isWassalliServiceOrder(Map order) {
    final itemsText =
        '${order['items_description'] ?? ''} ${order['items_desc'] ?? ''} ${order['itemsDesc'] ?? ''} ${order['notes'] ?? ''}';
    return itemsText.contains('وصل لي') ||
        itemsText.contains('وصللي') ||
        itemsText.contains('مكان الاستلام:') ||
        itemsText.contains('مكان التوصيل:');
  }

  Map<String, String> _parseWassalliRoute(Map order) {
    final rawDesc =
        '${order['items_description'] ?? order['items_desc'] ?? order['itemsDesc'] ?? ''}';
    final rawAddress = (order['address'] ?? '').toString().trim();

    String pickup = '';
    String dropoff = '';

    final pickupMatch =
        RegExp(r'مكان الاستلام:\s*([^\n]+)').firstMatch(rawDesc);
    if (pickupMatch != null && pickupMatch.groupCount >= 1) {
      pickup = pickupMatch.group(1)!.trim();
    }

    final dropoffMatch =
        RegExp(r'مكان التوصيل:\s*([^\n]+)').firstMatch(rawDesc);
    if (dropoffMatch != null && dropoffMatch.groupCount >= 1) {
      dropoff = dropoffMatch.group(1)!.trim();
    }

    if ((pickup.isEmpty || dropoff.isEmpty) && rawAddress.contains('➡️')) {
      final parts = rawAddress.split('➡️');
      if (parts.length >= 2) {
        if (pickup.isEmpty) {
          pickup = parts[0].replaceFirst(RegExp(r'^\s*من:\s*'), '').trim();
        }
        if (dropoff.isEmpty) {
          dropoff = parts[1].replaceFirst(RegExp(r'^\s*إلى:\s*'), '').trim();
        }
      }
    }

    if (pickup.isEmpty) {
      pickup = 'نقطة الاستلام المحددة في الطلب';
    }
    if (dropoff.isEmpty) {
      dropoff = rawAddress.isNotEmpty
          ? rawAddress
          : 'موقع التسليم المحدد في الطلب';
    }

    return {
      'pickup': pickup,
      'dropoff': dropoff,
    };
  }

  Widget _buildWassalliTwoStepRouteCard(
    BuildContext context,
    AppState appState,
    Map order,
    String orderId,
    String orderStatus,
  ) {
    final route = _parseWassalliRoute(order);
    final pickupLocation = _cleanAddressDisplay(route['pickup']!);
    final dropoffLocation = _cleanAddressDisplay(route['dropoff']!);

    final pickupCoords = appState.extractPickupCoordinatesFromOrder(order);
    final dropoffCoords = appState.extractDropoffCoordinatesFromOrder(order);

    final bool hasCompletedDeliveryPhase = orderStatus == 'arrivedToCustomer' ||
        orderStatus == 'arrived' ||
        orderStatus == 'delivered';
    final bool isPickupDone =
        hasCompletedDeliveryPhase || _pickedUpWassalliOrderIds.contains(orderId);
    final bool isOnDeliveryLeg =
        hasCompletedDeliveryPhase || (orderStatus == 'onTheWay' && isPickupDone);

    final String activeTargetLocation =
        isOnDeliveryLeg ? dropoffLocation : pickupLocation;

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.amber.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border:
            Border.all(color: Colors.amber.withValues(alpha: 0.55), width: 1.2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.route_rounded, color: Colors.amber, size: 18),
              SizedBox(width: 6),
              Expanded(
                child: Text(
                  'مسار "وصل لي": استلام الغرض أولاً ثم التوصيل',
                  style: TextStyle(
                    color: Colors.amber,
                    fontWeight: FontWeight.bold,
                    fontSize: 12.5,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: !isOnDeliveryLeg
                  ? Colors.amber.withValues(alpha: 0.16)
                  : Colors.black26,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: !isOnDeliveryLeg
                    ? Colors.amber
                    : Colors.greenAccent.withValues(alpha: 0.5),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      isPickupDone
                          ? Icons.check_circle
                          : Icons.looks_one_rounded,
                      color: isPickupDone ? Colors.greenAccent : Colors.amber,
                      size: 18,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'الخطوة 1 (أولاً): التوجه إلى نقطة الاستلام وأخذ الغرض',
                        style: TextStyle(
                          color:
                              isPickupDone ? Colors.greenAccent : Colors.white,
                          fontWeight: FontWeight.bold,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  'نقطة الاستلام: $pickupLocation',
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          side: const BorderSide(color: Colors.amber),
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8)),
                        ),
                        onPressed: () => _openMap(
                          route['pickup']!,
                          explicitCoords: pickupCoords,
                        ),
                        icon: const Icon(Icons.near_me,
                            color: Colors.amber, size: 15),
                        label: const Text(
                          'ملاحة لنقطة الاستلام',
                          style: TextStyle(
                              color: Colors.amber,
                              fontSize: 11,
                              fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                    if (!isPickupDone) ...[
                      const SizedBox(width: 8),
                      Expanded(
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.amber,
                            foregroundColor: Colors.black,
                            padding: const EdgeInsets.symmetric(vertical: 6),
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(8)),
                          ),
                          onPressed: () {
                            setState(() {
                              _pickedUpWassalliOrderIds.add(orderId);
                            });
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text(
                                    'تم تأكيد استلام الغرض — توجه الآن إلى موقع التسليم 🎯'),
                              ),
                            );
                          },
                          icon: const Icon(Icons.inventory_2,
                              color: Colors.black, size: 15),
                          label: const Text(
                            'تم الاستلام ← التسليم',
                            style: TextStyle(
                                fontSize: 11, fontWeight: FontWeight.bold),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: isOnDeliveryLeg
                  ? Colors.cyan.withValues(alpha: 0.14)
                  : Colors.black26,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: isOnDeliveryLeg ? Colors.cyanAccent : Colors.white24,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.looks_two_rounded,
                      color: isOnDeliveryLeg ? Colors.cyanAccent : Colors.grey,
                      size: 18,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'الخطوة 2 (ثانياً): التوجه إلى موقع التسليم لإيصال الغرض',
                        style: TextStyle(
                          color: isOnDeliveryLeg
                              ? Colors.cyanAccent
                              : Colors.white70,
                          fontWeight: FontWeight.bold,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  'موقع التسليم: $dropoffLocation',
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          side: BorderSide(
                              color: isOnDeliveryLeg
                                  ? Colors.cyanAccent
                                  : Colors.white38),
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8)),
                        ),
                        onPressed: () => _openMap(
                          route['dropoff']!,
                          explicitCoords: dropoffCoords,
                        ),
                        icon: Icon(
                          Icons.flag,
                          color:
                              isOnDeliveryLeg ? Colors.cyanAccent : Colors.grey,
                          size: 15,
                        ),
                        label: Text(
                          'ملاحة لموقع التسليم',
                          style: TextStyle(
                            color: isOnDeliveryLeg
                                ? Colors.cyanAccent
                                : Colors.grey,
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        side: const BorderSide(color: Colors.amber),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 6),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8)),
                      ),
                      onPressed: () => _openMap(
                        route['dropoff']!,
                        explicitCoords: dropoffCoords,
                        preferPinSearch: true,
                      ),
                      icon:
                          const Icon(Icons.place, color: Colors.amber, size: 15),
                      label: const Text(
                        'دبوس الخريطة',
                        style: TextStyle(
                          color: Colors.amber,
                          fontSize: 10.5,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Text(
            'الوجهة الحالية للمندوب: $activeTargetLocation',
            style: const TextStyle(
                color: Colors.amberAccent,
                fontSize: 11.5,
                fontWeight: FontWeight.bold),
          ),
        ],
      ),
    );
  }

  double _resolveProductsPrice(AppState appState, Map order) {
    if (_isWassalliServiceOrder(order)) return 0.0;
    return appState.getOrderProductsTotal(order);
  }

  double _resolveFixedProductsPriceForRepricing(AppState appState, Map order) {
    if (_isWassalliServiceOrder(order)) return 0.0;
    final totalProducts = appState.getOrderProductsTotal(order);
    final variableProducts =
        double.tryParse(order['variable_items_price']?.toString() ?? '0') ??
            0.0;
    final fixedOnly = totalProducts - variableProducts;
    return fixedOnly > 0 ? fixedOnly : 0.0;
  }

  void _showCourierReviewsDialog(
    BuildContext context,
    AppState appState,
    String courierId,
    String courierName,
    double avgRating,
    int totalRatings,
  ) {
    final reviews = appState.getCourierReviewsList(
      courierId: courierId,
      courierName: courierName,
    );

    showDialog(
      context: context,
      builder: (ctx) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          backgroundColor: const Color(0xFF1E1E1E),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: Colors.amber.withValues(alpha: 0.45)),
          ),
          title: Row(
            children: [
              const Icon(Icons.star_rounded, color: Colors.amber),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  totalRatings > 0
                      ? 'تقييمك: ${avgRating.toStringAsFixed(1)} ⭐ ($totalRatings تقييم)'
                      : 'تقييماتي وملاحظات العملاء',
                  style: const TextStyle(
                    color: Colors.amber,
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: double.maxFinite,
            height: 320,
            child: reviews.isEmpty
                ? const Center(
                    child: Text(
                      'لا توجد تقييمات مسجلة لك حتى الآن — واصل التميز لكسب التقييمات 🌟',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.grey, fontSize: 13),
                    ),
                  )
                : ListView.builder(
                    itemCount: reviews.length,
                    itemBuilder: (_, idx) {
                      final r = reviews[idx];
                      final rVal =
                          double.tryParse(r['rating']?.toString() ?? '0') ??
                              0.0;
                      final comment = (r['comment'] ?? '').toString().trim();
                      final orderRef = (r['order_id'] ?? '').toString().trim();
                      return Card(
                        color: const Color(0xFF121212),
                        margin: const EdgeInsets.symmetric(vertical: 4),
                        child: ListTile(
                          leading: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(
                              color: Colors.amber.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              '${rVal.toStringAsFixed(1)} ⭐',
                              style: const TextStyle(
                                color: Colors.amber,
                                fontWeight: FontWeight.bold,
                                fontSize: 12,
                              ),
                            ),
                          ),
                          title: Text(
                            comment.isNotEmpty
                                ? comment
                                : 'تقييم بدون تعليق إضافي',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12.5,
                            ),
                          ),
                          subtitle: orderRef.isNotEmpty
                              ? Text(
                                  'طلب ${formatUnifiedOrderCode(orderRef, isAdmin: false)}',
                                  style: const TextStyle(
                                    color: Colors.white54,
                                    fontSize: 11,
                                  ),
                                )
                              : null,
                        ),
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إغلاق', style: TextStyle(color: Colors.amber)),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final appState = Provider.of<AppState>(context);
    final courier = appState.currentCourier;

    final pendingOrdersCount = courier != null
        ? appState.orders.where((o) {
            if (o is! Map || !_isOrderAssignedToCourier(o, courier)) {
              return false;
            }
            final orderStatus = o['status']?.toString().trim() ?? '';
            return orderStatus == 'waitingCourierApproval' ||
                orderStatus == 'approvedByCustomer' ||
                orderStatus == 'finalPricingApproved' ||
                orderStatus == 'final_pricing_approved' ||
                orderStatus == 'waitingPricing' ||
                orderStatus == 'pendingPricing';
          }).length
        : 0;

    return GestureDetector(
      onTap: () => FocusScope.of(context).unfocus(),
      child: Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          backgroundColor: const Color(0xFF121212),
          appBar: AppBar(
            backgroundColor: const Color(0xFF1E1E1E),
            elevation: 2,
            title: Text(
              courier == null
                  ? 'لوحة المندوب'
                  : 'لوحة المندوب: ${courier['name']}',
              style: const TextStyle(
                  color: Colors.amber,
                  fontWeight: FontWeight.bold,
                  fontSize: 16),
            ),
            actions: [
              if (courier != null) ...[
                Stack(
                  alignment: Alignment.center,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.notifications_active,
                          color: Colors.amber, size: 24),
                      tooltip: 'سجل الإشعارات الفورية',
                      onPressed: () {
                        showDialog(
                          context: context,
                          builder: (ctx) => Directionality(
                            textDirection: TextDirection.rtl,
                            child: AlertDialog(
                              backgroundColor: const Color(0xFF1E1E1E),
                              title: const Row(
                                children: [
                                  Icon(Icons.notifications,
                                      color: Colors.amber),
                                  SizedBox(width: 8),
                                  Text('إشعارات المندوب 🛎️',
                                      style: TextStyle(
                                          color: Colors.amber, fontSize: 16)),
                                ],
                              ),
                              content: SizedBox(
                                width: double.maxFinite,
                                height: 350,
                                child: appState.notifications.isEmpty
                                    ? const Center(
                                        child: Text(
                                            'لا توجد إشعارات جديدة حالياً 📭',
                                            style:
                                                TextStyle(color: Colors.grey)))
                                    : ListView.builder(
                                        itemCount:
                                            appState.notifications.length,
                                        itemBuilder: (_, idx) {
                                          final notif =
                                              appState.notifications[idx];
                                          return Card(
                                            color: const Color(0xFF121212),
                                            margin: const EdgeInsets.symmetric(
                                                vertical: 4),
                                            child: ListTile(
                                              title: Text(
                                                  notif['title']?.toString() ??
                                                      '',
                                                  style: const TextStyle(
                                                      color: Colors.amber,
                                                      fontWeight:
                                                          FontWeight.bold,
                                                      fontSize: 13)),
                                              subtitle: Text(
                                                  notif['body']?.toString() ??
                                                      '',
                                                  style: const TextStyle(
                                                      color: Colors.white70,
                                                      fontSize: 12)),
                                              trailing: const Icon(
                                                  Icons.arrow_forward_ios,
                                                  color: Colors.amber,
                                                  size: 14),
                                              onTap: () {
                                                Navigator.pop(ctx);
                                                _handleCourierNotificationTap(
                                                    context, notif);
                                              },
                                            ),
                                          );
                                        },
                                      ),
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(ctx),
                                  child: const Text('إغلاق',
                                      style: TextStyle(color: Colors.grey)),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                    if (pendingOrdersCount > 0)
                      Positioned(
                        top: 8,
                        right: 8,
                        child: Container(
                          padding: const EdgeInsets.all(4),
                          decoration: const BoxDecoration(
                            color: Colors.red,
                            shape: BoxShape.circle,
                          ),
                          constraints:
                              const BoxConstraints(minWidth: 18, minHeight: 18),
                          child: Text(
                            '$pendingOrdersCount',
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
                IconButton(
                  icon: const Icon(Icons.logout, color: Colors.redAccent),
                  tooltip: 'تسجيل الخروج',
                  onPressed: () async {
                    await _persistDailyAttendance(
                      appState,
                      courier,
                      turnOn: false,
                      silent: true,
                    );
                    await _locationSubscription?.cancel();
                    final prefs = await SharedPreferences.getInstance();
                    await prefs.remove('saved_courier_session');
                    await appState.logoutCourier();
                    if (context.mounted) Navigator.pop(context);
                  },
                ),
              ],
            ],
          ),
          body: Column(
            children: [
              _buildNetworkStatusBar(appState),
              Expanded(
                child: _isLoadingSession
                    ? const Center(
                        child: CircularProgressIndicator(color: Colors.amber),
                      )
                    : (courier == null
                        ? const Center(
                            child: Text('عذراً، يرجى تسجيل الدخول مجدداً ⚠️',
                                style: TextStyle(color: Colors.grey)))
                        : _buildCourierOrdersListWithTabs(appState, courier)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCourierOrdersListWithTabs(
      AppState appState, Map<String, dynamic> courier) {
    final courierNameRaw = (courier['name'] ?? '').toString().trim();
    final courierId = (courier['id'] ?? '').toString().trim();

    final ratingInfo = appState.getCourierRatingInfo(
      courierId: courierId,
      courierName: courierNameRaw,
    );
    final double avgRating =
        double.tryParse(ratingInfo?['avg']?.toString() ?? '0.0') ?? 0.0;
    final int totalRatings =
        int.tryParse(ratingInfo?['total']?.toString() ?? '0') ?? 0;

    final myOrders = appState.orders
        .where((o) => o is Map && _isOrderAssignedToCourier(o, courier))
        .toList();

    final bool isBusy = _isCourierBusyFromOrders(myOrders);
    _scheduleAvailabilitySync(appState, courier, isBusy);

    final completedOrders = myOrders.where((o) {
      return o['status']?.toString().trim() == 'delivered';
    }).toList();

    final unsettledDeliveredOrders = completedOrders.where((o) {
      return o['is_settled'] != true;
    }).toList();

    final activeOrders = myOrders
        .where((o) =>
            o['status'] != 'delivered' &&
            o['status'] != 'cancelled' &&
            o['status'] != 'cancelledByCustomer')
        .toList();

    final cancelledOrders = myOrders
        .where((o) =>
            o['status'] == 'cancelled' || o['status'] == 'cancelledByCustomer')
        .toList();

    var totalEarnings = 0.0;
    var completedCount = completedOrders.length;
    for (final order in unsettledDeliveredOrders) {
      totalEarnings +=
          double.tryParse(order['delivery_fee']?.toString() ?? '0') ?? 0.0;
    }

    final adminCommission = totalEarnings * 0.20;
    final courierNetEarnings = totalEarnings - adminCommission;
    final isStoreOpen = _isStoreCurrentlyOpen(appState);
    final isActiveToday = _isCheckedInToday && isStoreOpen;

    return DefaultTabController(
      length: 3,
      child: Padding(
        padding: const EdgeInsets.all(12.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildDailyAttendanceCard(appState, courier, isBusy),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFF1E1E1E),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: !isActiveToday
                      ? Colors.grey.withValues(alpha: 0.4)
                      : (isBusy
                          ? Colors.orangeAccent.withValues(alpha: 0.5)
                          : Colors.greenAccent.withValues(alpha: 0.45)),
                ),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    children: [
                      const CircleAvatar(
                        backgroundColor: Colors.amber,
                        radius: 18,
                        child: Icon(Icons.delivery_dining,
                            color: Colors.black, size: 20),
                      ),
                      const SizedBox(width: 10),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('الكابتن: ${courier['name']}',
                              style: const TextStyle(
                                  color: Colors.amber,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 15)),
                          const SizedBox(height: 4),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 2),
                            decoration: BoxDecoration(
                              color: !isActiveToday
                                  ? Colors.grey.withValues(alpha: 0.2)
                                  : (isBusy
                                      ? Colors.orange.withValues(alpha: 0.2)
                                      : Colors.green.withValues(alpha: 0.2)),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              !isActiveToday
                                  ? 'حالتك الآن: غير مداوم اليوم'
                                  : (isBusy
                                      ? 'حالتك الآن: مشغول بطلب'
                                      : 'حالتك الآن: متاح لاستقبال الطلبات'),
                              style: TextStyle(
                                color: !isActiveToday
                                    ? Colors.grey
                                    : (isBusy
                                        ? Colors.orangeAccent
                                        : Colors.greenAccent),
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: () => _showCourierReviewsDialog(
                          context,
                          appState,
                          courierId,
                          courierNameRaw,
                          avgRating,
                          totalRatings,
                        ),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 5),
                          decoration: BoxDecoration(
                            color: Colors.amber.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                                color: Colors.amber.withValues(alpha: 0.45)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.star_rounded,
                                  color: Colors.amber, size: 16),
                              const SizedBox(width: 4),
                              Text(
                                totalRatings > 0
                                    ? '${avgRating.toStringAsFixed(1)} ($totalRatings)'
                                    : 'جديد ⭐',
                                style: const TextStyle(
                                  color: Colors.amber,
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                            color: Colors.black26,
                            borderRadius: BorderRadius.circular(10)),
                        child: Text('إجمالي الطلبات: ${myOrders.length}',
                            style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 11.5,
                                fontWeight: FontWeight.bold)),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFF1E1E1E),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                    color: Colors.green.withValues(alpha: 0.4), width: 1.5),
              ),
              child: Column(
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      Column(
                        children: [
                          const Text('الطلبات المكتملة ✅',
                              style:
                                  TextStyle(color: Colors.grey, fontSize: 11)),
                          const SizedBox(height: 4),
                          Text('$completedCount',
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 15,
                                  fontWeight: FontWeight.bold)),
                        ],
                      ),
                      Container(width: 1, height: 30, color: Colors.white24),
                      Column(
                        children: [
                          const Text('إجمالي التوصيل 💰',
                              style:
                                  TextStyle(color: Colors.grey, fontSize: 11)),
                          const SizedBox(height: 4),
                          Text('${totalEarnings.toStringAsFixed(0)} ر.ي',
                              style: const TextStyle(
                                  color: Colors.amber,
                                  fontSize: 15,
                                  fontWeight: FontWeight.bold)),
                        ],
                      ),
                    ],
                  ),
                  const Divider(color: Colors.white12, height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                          'عمولة الإدارة (20%): ${adminCommission.toStringAsFixed(0)} ر.ي',
                          style: const TextStyle(
                              color: Colors.redAccent, fontSize: 12)),
                      Text(
                          'صافيك (80%): ${courierNetEarnings.toStringAsFixed(0)} ر.ي',
                          style: const TextStyle(
                              color: Colors.greenAccent,
                              fontWeight: FontWeight.bold,
                              fontSize: 13)),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 15),
            Container(
              decoration: BoxDecoration(
                color: const Color(0xFF1E1E1E),
                borderRadius: BorderRadius.circular(12),
              ),
              child: TabBar(
                labelColor: Colors.amber,
                unselectedLabelColor: Colors.grey,
                indicatorColor: Colors.amber,
                tabs: [
                  Tab(text: 'النشطة (${activeOrders.length})'),
                  Tab(text: 'المكتملة (${completedOrders.length})'),
                  Tab(text: 'الملغية (${cancelledOrders.length})'),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Expanded(
              child: TabBarView(
                children: [
                  RefreshIndicator(
                    color: Colors.amber,
                    onRefresh: () async {
                      await appState.fetchOrders();
                      await _evaluateDailyAttendance(appState, courier);
                    },
                    child: _buildOrdersListView(
                        appState, activeOrders, 'لا توجد طلبات نشطة حالياً 📦'),
                  ),
                  RefreshIndicator(
                    color: Colors.amber,
                    onRefresh: () async {
                      await appState.fetchOrders();
                      await _evaluateDailyAttendance(appState, courier);
                    },
                    child: _buildOrdersListView(
                        appState, completedOrders, 'لا توجد طلبات مكتملة 📭'),
                  ),
                  RefreshIndicator(
                    color: Colors.amber,
                    onRefresh: () async {
                      await appState.fetchOrders();
                      await _evaluateDailyAttendance(appState, courier);
                    },
                    child: _buildOrdersListView(
                        appState, cancelledOrders, 'لا توجد طلبات ملغية 🚫'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildOrdersListView(
      AppState appState, List ordersList, String emptyMessage) {
    if (ordersList.isEmpty) {
      return Center(
          child: Text(emptyMessage,
              style: const TextStyle(color: Colors.grey, fontSize: 14)));
    }

    return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      itemCount: ordersList.length,
      itemBuilder: (context, index) {
        final order = ordersList[index] as Map;
        final orderId = order['id'].toString();
        final courierOrderLabel =
            formatUnifiedOrderCode(orderId, isAdmin: false);
        final customerAddress =
            _cleanAddressDisplay(order['address']?.toString() ?? '');
        final rawAddress = order['address']?.toString() ?? '';
        final orderStatus = order['status']?.toString().trim() ?? '';
        final isUpdating = _updatingOrderIds.contains(orderId);
        final bool isWassalli = _isWassalliServiceOrder(order);
        final route = isWassalli ? _parseWassalliRoute(order) : null;
        final bool isDropoffLeg = isWassalli &&
            (orderStatus == 'arrivedToCustomer' ||
                orderStatus == 'arrived' ||
                orderStatus == 'delivered' ||
                _pickedUpWassalliOrderIds.contains(orderId));
        final String mapTargetAddress = isWassalli
            ? (isDropoffLeg ? route!['dropoff']! : route!['pickup']!)
            : rawAddress;
        final Map<String, double>? mapTargetCoords = isWassalli
            ? (isDropoffLeg
                ? appState.extractDropoffCoordinatesFromOrder(order)
                : appState.extractPickupCoordinatesFromOrder(order))
            : appState.extractDropoffCoordinatesFromOrder(order);

        final deliveryFee = appState.getOrderDeliveryFee(order);
        final productsPrice = _resolveProductsPrice(appState, order);
        final grandTotal = productsPrice + deliveryFee;
        final bool isFinalApproved = _isFinalPricingApprovedStatus(orderStatus);
        final bool requiresPricing =
            _needsProductsPricing(appState, order, productsPrice);

        return Card(
          color: const Color(0xFF1E1E1E),
          margin: const EdgeInsets.symmetric(vertical: 8),
          elevation: 4,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: Colors.amber.withValues(alpha: 0.2)),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (context) =>
                      OrderTrackingScreen(orderIdParam: orderId),
                ),
              );
            },
            child: Padding(
              padding: const EdgeInsets.all(14.0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text('طلب $courierOrderLabel',
                          style: const TextStyle(
                              color: Colors.amber,
                              fontWeight: FontWeight.bold,
                              fontSize: 16)),
                      Row(
                        children: [
                          IconButton(
                            style: IconButton.styleFrom(
                                backgroundColor:
                                    Colors.amber.withValues(alpha: 0.2)),
                            icon: const Icon(Icons.map,
                                color: Colors.amber, size: 20),
                            tooltip: 'تتبع الطلب',
                            onPressed: () {
                              Navigator.push(
                                context,
                                MaterialPageRoute(
                                  builder: (context) =>
                                      OrderTrackingScreen(orderIdParam: orderId),
                                ),
                              );
                            },
                          ),
                          const SizedBox(width: 6),
                          ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor:
                                  Colors.amber.withValues(alpha: 0.16),
                              foregroundColor: Colors.amber,
                              elevation: 0,
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 6),
                              minimumSize: Size.zero,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                                side: BorderSide(
                                    color: Colors.amber.withValues(alpha: 0.45)),
                              ),
                            ),
                            icon: const Icon(Icons.chat_rounded,
                                color: Colors.amber, size: 16),
                            label: const Text(
                              'المحادثة',
                              style: TextStyle(
                                color: Colors.amber,
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            onPressed: () =>
                                _openChatPickerForOrder(context, orderId),
                          ),
                        ],
                      ),
                    ],
                  ),
                  const Divider(color: Colors.white12, height: 16),
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.amber,
                      foregroundColor: Colors.black,
                      minimumSize: const Size(double.infinity, 44),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10)),
                      elevation: 1,
                    ),
                    onPressed: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) =>
                              OrderTrackingScreen(orderIdParam: orderId),
                        ),
                      );
                    },
                    icon: const Icon(Icons.map_rounded,
                        color: Colors.black, size: 18),
                    label: const Text(
                      '🗺️ اضغط هنا لتتبع خط سير الطلب 🚀',
                      style:
                          TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (isWassalli)
                    _buildWassalliTwoStepRouteCard(
                        context, appState, order, orderId, orderStatus),
                  Row(
                    children: [
                      const Icon(Icons.location_on,
                          size: 16, color: Colors.redAccent),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'العنوان: $customerAddress',
                          style: const TextStyle(
                              color: Colors.white70, fontSize: 13),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    height: 40,
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        side: const BorderSide(color: Colors.amber),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8)),
                      ),
                      icon: const Icon(Icons.map, color: Colors.amber, size: 16),
                      label: Text(
                        isWassalli
                            ? 'فتح الملاحة للوجهة الحالية في خرائط جوجل 🗺️'
                            : 'فتح اتجاهات الملاحة في خرائط جوجل 🗺️',
                        style: const TextStyle(
                            color: Colors.amber,
                            fontSize: 12,
                            fontWeight: FontWeight.bold),
                        overflow: TextOverflow.ellipsis,
                      ),
                      onPressed: () => _openMap(
                        mapTargetAddress,
                        explicitCoords: mapTargetCoords,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  _buildStructuredCourierItemsView(order),
                  const SizedBox(height: 6),
                  Text(
                      '🕒 وقت الطلب: ${OrderTimeHelper.formatDateTime(order['created_at'])}',
                      style: const TextStyle(color: Colors.grey, fontSize: 12)),
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                        color: Colors.black26,
                        borderRadius: BorderRadius.circular(8)),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                            requiresPricing
                                ? (productsPrice > 0
                                    ? '🛒 المنتجات المسعّرة: ${productsPrice.toStringAsFixed(0)} ر.ي + أصناف بانتظار تسعيرك ⏳'
                                    : '🛒 سعر المنتجات: بانتظار تسعير المندوب ⏳')
                                : '🛒 سعر المنتجات: ${productsPrice.toStringAsFixed(0)} ر.ي',
                            style: TextStyle(
                                color: requiresPricing
                                    ? Colors.orangeAccent
                                    : Colors.white70,
                                fontSize: 13,
                                fontWeight: requiresPricing
                                    ? FontWeight.bold
                                    : FontWeight.normal)),
                        const SizedBox(height: 4),
                        Text(
                            '🏍️ رسوم التوصيل: ${deliveryFee.toStringAsFixed(0)} ر.ي',
                            style: const TextStyle(
                                color: Colors.amber,
                                fontSize: 13,
                                fontWeight: FontWeight.bold)),
                        const Divider(color: Colors.white12, height: 8),
                        Text(
                            requiresPricing
                                ? '💰 الإجمالي المبدئي: ${grandTotal.toStringAsFixed(0)} ر.ي (+ غير المسعّر)'
                                : '💰 الإجمالي الكلي: ${grandTotal.toStringAsFixed(0)} ر.ي',
                            style: const TextStyle(
                                color: Colors.greenAccent,
                                fontWeight: FontWeight.bold,
                                fontSize: 14)),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text('📌 الحالة: ${appState.getArabicStatus(orderStatus)}',
                      style: const TextStyle(
                          color: Colors.cyanAccent,
                          fontSize: 13,
                          fontWeight: FontWeight.bold)),
                  const SizedBox(height: 12),
                  if (requiresPricing) ...[
                    Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: Colors.orange.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                            color: Colors.orangeAccent.withValues(alpha: 0.4)),
                      ),
                      child: const Text(
                        '💡 هذا الطلب يتطلب إدخال التسعيرة أولاً وإرسالها للعميل للموافقة قبل قبول الطلب والبدء بالتوصيل.',
                        style: TextStyle(
                            color: Colors.orangeAccent, fontSize: 11.5),
                      ),
                    ),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.deepOrangeAccent,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 11),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10)),
                        ),
                        onPressed: isUpdating
                            ? null
                            : () => _showProductsPricingDialog(
                                  context,
                                  appState,
                                  order,
                                  orderId,
                                  deliveryFee,
                                  productsPrice,
                                ),
                        icon: isUpdating
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: Colors.white))
                            : const Icon(Icons.price_check_rounded),
                        label: Text(
                          isUpdating
                              ? 'جاري إرسال السعر...'
                              : (productsPrice > 0
                                  ? 'إدخال التسعيرة وإرسالها للعميل 💲'
                                  : 'إدخال سعر المنتجات وإرساله للعميل 💲'),
                          style: const TextStyle(
                              fontWeight: FontWeight.bold, fontSize: 12.5),
                        ),
                      ),
                    ),
                  ] else if (orderStatus == 'pricingSentToCustomer' ||
                      orderStatus == 'finalPricingSentToCustomer' ||
                      orderStatus == 'final_pricing_sent_to_customer') ...[
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                          color: Colors.orange.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(8)),
                      child: Column(
                        children: [
                          const Text('⏳ بانتظار موافقة العميل على السعر...',
                              style: TextStyle(
                                  color: Colors.orangeAccent,
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold)),
                          const SizedBox(height: 6),
                          SizedBox(
                            width: double.infinity,
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                side: const BorderSide(
                                    color: Colors.orangeAccent),
                                foregroundColor: Colors.orangeAccent,
                                padding:
                                    const EdgeInsets.symmetric(vertical: 6),
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(8)),
                              ),
                              onPressed: isUpdating
                                  ? null
                                  : () => _showProductsPricingDialog(
                                        context,
                                        appState,
                                        order,
                                        orderId,
                                        deliveryFee,
                                        _resolveFixedProductsPriceForRepricing(
                                            appState, order),
                                      ),
                              icon: const Icon(Icons.edit, size: 15),
                              label: const Text(
                                'إعادة إدخال إجمالي سعر المنتجات',
                                style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.bold),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ] else if (isFinalApproved) ...[
                    Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: Colors.green.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                            color: Colors.greenAccent.withValues(alpha: 0.45)),
                      ),
                      child: const Text(
                        '✅ وافق العميل على السعر النهائي، يمكنك الآن بدء التوصيل مباشرة.',
                        style: TextStyle(
                            color: Colors.greenAccent,
                            fontSize: 11.5,
                            fontWeight: FontWeight.bold),
                      ),
                    ),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.green,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 11),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10)),
                        ),
                        onPressed: isUpdating
                            ? null
                            : () => _changeOrderStatus(
                                context, appState, orderId, 'onTheWay'),
                        icon: isUpdating
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: Colors.white))
                            : const Icon(Icons.delivery_dining_rounded),
                        label: Text(
                          isUpdating
                              ? 'جاري التحديث...'
                              : 'بدء التوصيل إلى العميل 🚀',
                          style: const TextStyle(
                              fontWeight: FontWeight.bold, fontSize: 12.5),
                        ),
                      ),
                    ),
                  ] else if (orderStatus == 'waitingCourierApproval' ||
                      orderStatus == 'approvedByCustomer' ||
                      orderStatus == 'acceptedByCourier') ...[
                    Row(
                      children: [
                        Expanded(
                          flex: 2,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.green,
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(vertical: 10),
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10)),
                            ),
                            onPressed: isUpdating
                                ? null
                                : () => _changeOrderStatus(
                                    context, appState, orderId, 'onTheWay'),
                            icon: isUpdating
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2, color: Colors.white))
                                : const Icon(Icons.check_circle),
                            label: Text(
                              isUpdating
                                  ? 'جاري التحديث...'
                                  : (orderStatus == 'acceptedByCourier'
                                      ? 'بدء التوصيل 🚀'
                                      : 'قبول الطلب والبدء 🚀'),
                              style: const TextStyle(
                                  fontWeight: FontWeight.bold, fontSize: 12),
                            ),
                          ),
                        ),
                        if (orderStatus != 'acceptedByCourier') ...[
                          const SizedBox(width: 8),
                          Expanded(
                            flex: 1,
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                side: const BorderSide(color: Colors.redAccent),
                                foregroundColor: Colors.redAccent,
                                padding:
                                    const EdgeInsets.symmetric(vertical: 10),
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(10)),
                              ),
                              onPressed: isUpdating
                                  ? null
                                  : () => _changeOrderStatus(context, appState,
                                      orderId, 'rejectedByCourier'),
                              icon: const Icon(Icons.close, size: 16),
                              label: const Text(
                                'رفض',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold, fontSize: 12),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ] else if (orderStatus == 'onTheWay' ||
                      orderStatus == 'on_the_way') ...[
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.amber,
                          foregroundColor: Colors.black,
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10)),
                        ),
                        onPressed: isUpdating
                            ? null
                            : () => _changeOrderStatus(context, appState,
                                orderId, 'arrivedToCustomer'),
                        icon: isUpdating
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: Colors.black))
                            : const Icon(Icons.location_pin),
                        label: Text(
                          isUpdating
                              ? 'جاري التحديث...'
                              : 'وصلت إلى الموقع 📍',
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                  ] else if (orderStatus == 'arrivedToCustomer' ||
                      orderStatus == 'arrived') ...[
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.blueAccent,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10)),
                        ),
                        onPressed: isUpdating
                            ? null
                            : () => _changeOrderStatus(
                                context, appState, orderId, 'delivered'),
                        icon: isUpdating
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: Colors.white))
                            : const Icon(Icons.done_all),
                        label: Text(
                          isUpdating
                              ? 'جاري التحديث...'
                              : 'تم التسليم بنجاح ✅',
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
