import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../providers/app_state.dart';
import '../widgets/curved_order_tracking_widget.dart';
import 'order_time_helper.dart';

class _OrderLineItem {
  final String name;
  final String quantityText;
  final String priceText;

  const _OrderLineItem({
    required this.name,
    required this.quantityText,
    required this.priceText,
  });
}

class _OrderSectionGroup {
  final String sectionTitle;
  final String sectionKind;
  final List<_OrderLineItem> items;

  const _OrderSectionGroup({
    required this.sectionTitle,
    required this.sectionKind,
    required this.items,
  });
}

class OrderTrackingScreen extends StatefulWidget {
  final Map<String, dynamic>? orderMap;
  final String? orderIdParam;

  const OrderTrackingScreen({super.key, this.orderMap, this.orderIdParam});

  @override
  State<OrderTrackingScreen> createState() => _OrderTrackingScreenState();
}

class _OrderTrackingScreenState extends State<OrderTrackingScreen>
    with SingleTickerProviderStateMixin {
  final MapController _mapController = MapController();
  LatLng? _courierPosition;
  LatLng _customerPosition =
      const LatLng(13.5795, 44.0209); // مركز تعز الافتراضي
  bool _hasCustomCustomerCoords = false;
  bool _followCourier = true;
  bool _hasFittedInitialBounds = false;

  RealtimeChannel? _orderChannel;
  RealtimeChannel? _locationChannel;
  Timer? _locationPollTimer;

  Map<String, dynamic>? _fetchedOrderFallback;
  bool _isFetchingOrder = false;

  Map<String, dynamic>? _restaurantRatingData;
  Map<String, dynamic>? _courierRatingData;
  bool _isLoadingRatings = false;
  bool _isSubmittingOrderAction = false;
  String? _lastObservedStatus;
  String? _lastObservedCourier;
  String? _lastObservedCourierId;
  String? _activeLocationChannelKey;

  late final AnimationController _pulseController;

  bool _isPrivilegedUser(AppState appState) {
    return appState.isAdminLoggedIn || appState.currentCourier != null;
  }

  String _resolveTargetOrderId() {
    final fromParam = widget.orderIdParam?.trim() ?? '';
    if (fromParam.isNotEmpty) return fromParam;
    return widget.orderMap?['id']?.toString().trim() ?? '';
  }

  String _formatTrackingOrderCode(String orderId, bool isPrivileged) {
    final cleanId = orderId.trim();
    if (cleanId.isEmpty) return '';
    if (isPrivileged) return '#$cleanId';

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
    return '#${buf.toString()}';
  }

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    )..repeat(reverse: true);

    final String targetId = _resolveTargetOrderId();
    if (targetId.isNotEmpty) {
      Map<String, dynamic>? sourceOrder = widget.orderMap;
      if (sourceOrder == null) {
        final appState = context.read<AppState>();
        final found = appState.orders.where(
          (o) => o['id']?.toString().trim() == targetId,
        );
        if (found.isNotEmpty) {
          sourceOrder = Map<String, dynamic>.from(found.first);
        }
      }

      if (sourceOrder != null) {
        _applyInitialOrderSnapshot(sourceOrder);
      } else {
        unawaited(_fetchOrderFromSupabase(targetId));
      }

      _subscribeToOrderUpdates(targetId);
      unawaited(_fetchOrderRatings(targetId));
    }
  }

  void _applyInitialOrderSnapshot(Map<String, dynamic> sourceOrder) {
    _lastObservedStatus = sourceOrder['status']?.toString().trim();
    _lastObservedCourier =
        sourceOrder['assigned_courier']?.toString().trim();
    _lastObservedCourierId = sourceOrder['courier_id']?.toString().trim();
    _extractCustomerCoordinates(sourceOrder);

    final appState = context.read<AppState>();
    // إتاحة تتبع الموقع الحي للمشرف والمندوب فقط
    final isAdminOrCourier = _isPrivilegedUser(appState);
    final initialCourier = _lastObservedCourier ?? '';
    final initialCourierId = _lastObservedCourierId ?? '';

    if (isAdminOrCourier &&
        (initialCourier.isNotEmpty || initialCourierId.isNotEmpty)) {
      unawaited(_fetchAndListenCourierLocation(
        courierNameOrId:
            initialCourierId.isNotEmpty ? initialCourierId : initialCourier,
        courierId: initialCourierId,
        courierName: initialCourier,
      ));
    }
  }

  Future<void> _fetchOrderFromSupabase(String orderId) async {
    if (mounted) {
      setState(() => _isFetchingOrder = true);
    }
    try {
      final row = await Supabase.instance.client
          .from('orders')
          .select()
          .eq('id', orderId)
          .maybeSingle();

      if (row != null && mounted) {
        final orderMap = Map<String, dynamic>.from(row);
        setState(() {
          _fetchedOrderFallback = orderMap;
          _isFetchingOrder = false;
        });
        _applyInitialOrderSnapshot(orderMap);
      } else if (mounted) {
        setState(() => _isFetchingOrder = false);
      }
    } catch (e) {
      debugPrint('تعذر جلب بيانات الطلب من السيرفر: $e');
      if (mounted) {
        setState(() => _isFetchingOrder = false);
      }
    }
  }

  void safeMoveMapTo(LatLng point, double zoom) {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      try {
        _mapController.move(point, zoom);
      } catch (e) {
        debugPrint('تعذر تحريك الخريطة حالياً: $e');
      }
    });
  }

  void _fitCustomerAndCourierBounds() {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      try {
        if (_courierPosition != null && _hasCustomCustomerCoords) {
          final bounds = LatLngBounds.fromPoints([
            _courierPosition!,
            _customerPosition,
          ]);
          _mapController.fitCamera(
            CameraFit.bounds(
              bounds: bounds,
              padding: const EdgeInsets.all(55),
            ),
          );
        } else if (_courierPosition != null) {
          _mapController.move(_courierPosition!, 16.5);
        } else {
          _mapController.move(_customerPosition, 16.5);
        }
      } catch (e) {
        debugPrint('تعذر توسيط الخريطة: $e');
      }
    });
  }

  Future<void> _fetchOrderRatings(String orderId) async {
    final intOrderId = int.tryParse(orderId.trim());
    if (intOrderId == null) return;
    if (mounted) {
      setState(() => _isLoadingRatings = true);
    }
    try {
      final rows = await Supabase.instance.client
          .from('ratings_and_reviews')
          .select(
              'id, order_id, target_type, target_id, rating, comment, created_at')
          .eq('order_id', intOrderId);
      Map<String, dynamic>? restRes;
      Map<String, dynamic>? courierRes;
      for (final raw in (rows as List)) {
        if (raw is Map) {
          final map = Map<String, dynamic>.from(raw);
          final targetType = map['target_type']?.toString().trim();
          if (targetType == 'restaurant') {
            restRes = map;
          } else if (targetType == 'courier') {
            courierRes = map;
          }
        }
      }
      if (mounted) {
        setState(() {
          _restaurantRatingData = restRes;
          _courierRatingData = courierRes;
          _isLoadingRatings = false;
        });
      }
    } catch (e) {
      debugPrint('خطأ في جلب التقييمات: $e');
      if (mounted) setState(() => _isLoadingRatings = false);
    }
  }

  LatLng? _parseLatLngFromText(String text) {
    if (text.isEmpty) return null;
    final matches = RegExp(
      r'\(\s*([+-]?\d+(?:\.\d+)?)\s*,\s*([+-]?\d+(?:\.\d+)?)\s*\)',
    ).allMatches(text).toList();
    if (matches.isEmpty) return null;

    for (final match in matches.reversed) {
      final lat = double.tryParse(match.group(1) ?? '');
      final lng = double.tryParse(match.group(2) ?? '');
      if (lat != null &&
          lng != null &&
          (lat != 0.0 || lng != 0.0) &&
          lat >= -90 &&
          lat <= 90 &&
          lng >= -180 &&
          lng <= 180) {
        return LatLng(lat, lng);
      }
    }
    return null;
  }

  void _extractCustomerCoordinates(Map<String, dynamic>? order) {
    if (order == null) return;
    final String address = order['address']?.toString() ?? '';
    final String itemsDesc = (order['items_description'] ??
            order['items_desc'] ??
            order['itemsDesc'] ??
            '')
        .toString();

    try {
      final latVal = double.tryParse(order['lat']?.toString() ?? '') ??
          double.tryParse(order['latitude']?.toString() ?? '') ??
          double.tryParse(order['customer_lat']?.toString() ?? '') ??
          double.tryParse(order['delivery_lat']?.toString() ?? '');
      final lngVal = double.tryParse(order['lng']?.toString() ?? '') ??
          double.tryParse(order['lon']?.toString() ?? '') ??
          double.tryParse(order['longitude']?.toString() ?? '') ??
          double.tryParse(order['customer_lng']?.toString() ?? '') ??
          double.tryParse(order['delivery_lng']?.toString() ?? '');

      if (latVal != null &&
          lngVal != null &&
          (latVal != 0.0 || lngVal != 0.0) &&
          latVal >= -90 &&
          latVal <= 90 &&
          lngVal >= -180 &&
          lngVal <= 180) {
        if (mounted) {
          setState(() {
            _customerPosition = LatLng(latVal, lngVal);
            _hasCustomCustomerCoords = true;
          });
        }
        return;
      }

      final parsedPoint =
          _parseLatLngFromText(address) ?? _parseLatLngFromText(itemsDesc);
      if (parsedPoint != null && mounted) {
        setState(() {
          _customerPosition = parsedPoint;
          _hasCustomCustomerCoords = true;
        });
      }
    } catch (e) {
      debugPrint('استخدام موقع تعز الافتراضي: $e');
    }
  }

  void _handleOrderRealtimePayload(Map<String, dynamic> record) {
    if (record.isEmpty || !mounted) return;
    _fetchedOrderFallback = Map<String, dynamic>.from(record);

    final nextStatus = record['status']?.toString().trim();
    final nextCourier = record['assigned_courier']?.toString().trim() ?? '';
    final nextCourierId = record['courier_id']?.toString().trim() ?? '';

    final statusChanged = nextStatus != null &&
        nextStatus.isNotEmpty &&
        nextStatus != _lastObservedStatus;
    final courierChanged =
        (nextCourier.isNotEmpty && nextCourier != _lastObservedCourier) ||
            (nextCourierId.isNotEmpty &&
                nextCourierId != _lastObservedCourierId);

    _lastObservedStatus = nextStatus;
    if (nextCourier.isNotEmpty) {
      _lastObservedCourier = nextCourier;
    }
    if (nextCourierId.isNotEmpty) {
      _lastObservedCourierId = nextCourierId;
    }

    _extractCustomerCoordinates(record);
    if (statusChanged || courierChanged) {
      unawaited(context.read<AppState>().fetchOrders());
    }
    if (nextStatus == 'delivered' && statusChanged) {
      final orderId = record['id']?.toString() ?? '';
      if (orderId.isNotEmpty) {
        unawaited(_fetchOrderRatings(orderId));
      }
    }

    final appState = context.read<AppState>();
    final isAdminOrCourier = _isPrivilegedUser(appState);
    final effectiveCourier =
        nextCourierId.isNotEmpty ? nextCourierId : nextCourier;

    if (isAdminOrCourier &&
        effectiveCourier.isNotEmpty &&
        (_locationChannel == null || courierChanged)) {
      unawaited(_fetchAndListenCourierLocation(
        courierNameOrId: effectiveCourier,
        courierId: nextCourierId,
        courierName: nextCourier,
      ));
    }

    if (mounted) {
      setState(() {});
    }
  }

  void _subscribeToOrderUpdates(String orderId) {
    _orderChannel = Supabase.instance.client
        .channel('public:orders:id=eq.$orderId')
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'orders',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'id',
            value: orderId,
          ),
          callback: (payload) {
            _handleOrderRealtimePayload(payload.newRecord);
          },
        )
        .subscribe();
  }

  Set<String> _buildCourierCandidateKeys({
    required String courierNameOrId,
    String? courierId,
    String? courierName,
  }) {
    final keys = <String>{};
    void addKey(String? val) {
      final t = val?.trim() ?? '';
      if (t.isNotEmpty) keys.add(t);
    }

    addKey(courierNameOrId);
    addKey(courierId);
    addKey(courierName);

    if (mounted) {
      final appState = context.read<AppState>();
      for (final c in appState.couriers) {
        final name = c['name']?.toString().trim() ?? '';
        final id = c['id']?.toString().trim() ?? '';
        final phone = c['phone']?.toString().trim() ?? '';
        final matchesAny = keys.any(
          (k) =>
              k.toLowerCase() == name.toLowerCase() ||
              k == id ||
              (phone.isNotEmpty && k == phone),
        );
        if (matchesAny) {
          addKey(id);
          addKey(name);
          addKey(phone);
        }
      }
    }
    return keys;
  }

  LatLng? _extractCourierLatLngFromRow(Map<String, dynamic> row) {
    final rawLat = row['latitude'] ?? row['lat'];
    final rawLng = row['longitude'] ?? row['lng'] ?? row['lon'];
    final lat = double.tryParse(rawLat?.toString() ?? '');
    final lng = double.tryParse(rawLng?.toString() ?? '');
    if (lat != null &&
        lng != null &&
        (lat != 0.0 || lng != 0.0) &&
        lat >= -90 &&
        lat <= 90 &&
        lng >= -180 &&
        lng <= 180) {
      return LatLng(lat, lng);
    }
    return null;
  }

  Future<void> _fetchCourierRowOnce({
    required String orderId,
    required Set<String> candidateKeys,
  }) async {
    Map<String, dynamic>? foundRow;

    if (candidateKeys.isNotEmpty) {
      for (final key in candidateKeys) {
        try {
          final res = await Supabase.instance.client
              .from('courier_locations')
              .select()
              .eq('courier_id', key)
              .limit(1);
          if (res.isNotEmpty) {
            final row = Map<String, dynamic>.from(res.first);
            if (_extractCourierLatLngFromRow(row) != null) {
              foundRow = row;
              break;
            }
          }
        } catch (_) {}
      }
    }

    if (foundRow != null && mounted) {
      final pos = _extractCourierLatLngFromRow(foundRow);
      if (pos != null) {
        final isFirstFix = _courierPosition == null;
        setState(() {
          _courierPosition = pos;
        });
        if (isFirstFix && !_hasFittedInitialBounds) {
          _hasFittedInitialBounds = true;
          _fitCustomerAndCourierBounds();
        } else if (_followCourier) {
          safeMoveMapTo(pos, 16.5);
        }
      }
    }
  }

  Future<void> _fetchAndListenCourierLocation({
    required String courierNameOrId,
    String? courierId,
    String? courierName,
  }) async {
    try {
      final String targetOrderId = _resolveTargetOrderId();
      final candidateKeys = _buildCourierCandidateKeys(
        courierNameOrId: courierNameOrId,
        courierId: courierId,
        courierName: courierName,
      );

      await _fetchCourierRowOnce(
        orderId: targetOrderId,
        candidateKeys: candidateKeys,
      );

      final channelKey = targetOrderId.isNotEmpty
          ? 'order_$targetOrderId'
          : (candidateKeys.isNotEmpty ? candidateKeys.first : 'live');

      if (_locationChannel == null || _activeLocationChannelKey != channelKey) {
        if (_locationChannel != null) {
          await Supabase.instance.client.removeChannel(_locationChannel!);
          _locationChannel = null;
        }
        _activeLocationChannelKey = channelKey;

        _locationChannel = Supabase.instance.client
            .channel('public:courier_locations:$channelKey')
            .onPostgresChanges(
              event: PostgresChangeEvent.all,
              schema: 'public',
              table: 'courier_locations',
              callback: (payload) {
                final newData = payload.newRecord;
                if (newData.isEmpty || !mounted) return;

                final recOrderId = newData['order_id']?.toString().trim() ?? '';
                final recCourierId =
                    newData['courier_id']?.toString().trim() ?? '';

                final matchesOrder =
                    targetOrderId.isNotEmpty && recOrderId == targetOrderId;
                final matchesCourier = candidateKeys.any(
                  (k) => k.toLowerCase() == recCourierId.toLowerCase(),
                );

                if (matchesOrder || matchesCourier) {
                  final nextPos = _extractCourierLatLngFromRow(newData);
                  if (nextPos != null) {
                    final isFirstFix = _courierPosition == null;
                    setState(() {
                      _courierPosition = nextPos;
                    });
                    if (isFirstFix && !_hasFittedInitialBounds) {
                      _hasFittedInitialBounds = true;
                      _fitCustomerAndCourierBounds();
                    } else if (_followCourier) {
                      safeMoveMapTo(nextPos, 17.0);
                    }
                  }
                }
              },
            )
            .subscribe();
      }

      _locationPollTimer?.cancel();
      _locationPollTimer = Timer.periodic(
        const Duration(seconds: 6),
        (_) => unawaited(
          _fetchCourierRowOnce(
            orderId: targetOrderId,
            candidateKeys: candidateKeys,
          ),
        ),
      );
    } catch (e) {
      debugPrint('خطأ في متابعة موقع المندوب: $e');
    }
  }

  String _formatDistanceToCourier() {
    if (_courierPosition == null) return '';
    final meters = const Distance().as(
      LengthUnit.Meter,
      _courierPosition!,
      _customerPosition,
    );
    if (meters < 1000) {
      return '${meters.round()} م';
    }
    return '${(meters / 1000).toStringAsFixed(1)} كم';
  }

  Future<void> _handleCustomerPricingDecision(
    BuildContext context,
    AppState appState,
    String orderId, {
    required bool approve,
    bool isFinalVariablePricing = false,
  }) async {
    if (_isSubmittingOrderAction) return;
    setState(() => _isSubmittingOrderAction = true);
    try {
      if (approve) {
        if (isFinalVariablePricing) {
          await appState.customerApprovePricing(orderId);
        } else {
          await appState.customerConfirmOrder(orderId);
        }
      } else {
        await appState.customerCancelOrder(orderId);
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(approve
                ? (isFinalVariablePricing
                    ? 'تمت الموافقة على السعر النهائي، جاري متابعة طلبك!'
                    : 'تم تأكيد السعر وإرسال الطلب للتنفيذ')
                : 'تم إلغاء الطلب بنجاح'),
            backgroundColor: approve ? Colors.green[700] : Colors.red[700],
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(e.toString().replaceAll('Exception: ', '')),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isSubmittingOrderAction = false);
      }
    }
  }

  Future<void> _showRestaurantRatingDialog(
      BuildContext parentContext, AppState appState, String orderId) async {
    double rating = 5.0;
    bool isSubmitting = false;
    final TextEditingController reviewController = TextEditingController();
    await showDialog(
      context: parentContext,
      builder: (dialogContext) => Directionality(
        textDirection: TextDirection.rtl,
        child: StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            backgroundColor: const Color(0xFF1E1E1E),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            title: const Text('تقييم المطعم وجودة الوجبة',
                style: TextStyle(color: Colors.amber, fontSize: 16)),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('كيف وجدت طعم وجودة الأكل من المطعم؟',
                    style: TextStyle(color: Colors.white70, fontSize: 13)),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: List.generate(5, (index) {
                    return IconButton(
                      icon: Icon(
                        index < rating ? Icons.star : Icons.star_border,
                        color: Colors.amber,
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
                const SizedBox(height: 16),
                TextField(
                  controller: reviewController,
                  style: const TextStyle(color: Colors.white),
                  maxLines: 3,
                  decoration: const InputDecoration(
                    labelText: 'اكتب ملاحظتك للمطعم (اختياري)',
                    labelStyle: TextStyle(color: Colors.grey, fontSize: 12),
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: isSubmitting
                    ? null
                    : () => Navigator.of(dialogContext).pop(),
                child: const Text('إغلاق', style: TextStyle(color: Colors.grey)),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(backgroundColor: Colors.amber),
                onPressed: isSubmitting
                    ? null
                    : () async {
                        setDialogState(() => isSubmitting = true);
                        try {
                          await appState.submitRestaurantRating(
                            orderId: orderId,
                            rating: rating,
                            reviewText: reviewController.text.trim(),
                          );
                          await _fetchOrderRatings(orderId);
                          if (mounted) setState(() {});
                          if (dialogContext.mounted) {
                            Navigator.of(dialogContext).pop();
                          }
                          if (parentContext.mounted) {
                            ScaffoldMessenger.of(parentContext).showSnackBar(
                              const SnackBar(
                                content: Text(
                                    'شكراً لك! تم إرسال تقييم المطعم بنجاح'),
                              ),
                            );
                          }
                        } catch (e) {
                          if (dialogContext.mounted) {
                            setDialogState(() => isSubmitting = false);
                          }
                          if (parentContext.mounted) {
                            ScaffoldMessenger.of(parentContext).showSnackBar(
                              SnackBar(
                                content: Text(e
                                    .toString()
                                    .replaceAll('Exception: ', '')),
                                backgroundColor: Colors.redAccent,
                              ),
                            );
                          }
                        }
                      },
                child: isSubmitting
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: Colors.black),
                      )
                    : const Text('إرسال التقييم',
                        style: TextStyle(
                            color: Colors.black, fontWeight: FontWeight.bold)),
              ),
            ],
          ),
        ),
      ),
    ).whenComplete(() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        reviewController.dispose();
      });
    });
  }

  Future<void> _showCourierRatingDialog(BuildContext parentContext,
      AppState appState, String orderId, String courierName) async {
    double rating = 5.0;
    bool isSubmitting = false;
    final TextEditingController reviewController = TextEditingController();
    await showDialog(
      context: parentContext,
      builder: (dialogContext) => Directionality(
        textDirection: TextDirection.rtl,
        child: StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            backgroundColor: const Color(0xFF1E1E1E),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            title: const Text('تقييم أداء المندوب وسرعة التوصيل',
                style: TextStyle(color: Colors.amber, fontSize: 16)),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('كيف كانت سرعة والتزام المندوب بالتوصيل؟',
                    style: TextStyle(color: Colors.white70, fontSize: 13)),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: List.generate(5, (index) {
                    return IconButton(
                      icon: Icon(
                        index < rating ? Icons.star : Icons.star_border,
                        color: Colors.amber,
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
                const SizedBox(height: 16),
                TextField(
                  controller: reviewController,
                  style: const TextStyle(color: Colors.white),
                  maxLines: 3,
                  decoration: const InputDecoration(
                    labelText: 'اكتب ملاحظتك عن المندوب (اختياري)',
                    labelStyle: TextStyle(color: Colors.grey, fontSize: 12),
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: isSubmitting
                    ? null
                    : () => Navigator.of(dialogContext).pop(),
                child: const Text('إغلاق', style: TextStyle(color: Colors.grey)),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(backgroundColor: Colors.amber),
                onPressed: isSubmitting
                    ? null
                    : () async {
                        setDialogState(() => isSubmitting = true);
                        try {
                          await appState.submitCourierRating(
                            orderId: orderId,
                            courierName:
                                courierName.isEmpty ? 'مندوب عام' : courierName,
                            rating: rating,
                            reviewText: reviewController.text.trim(),
                          );
                          await _fetchOrderRatings(orderId);
                          if (mounted) setState(() {});
                          if (dialogContext.mounted) {
                            Navigator.of(dialogContext).pop();
                          }
                          if (parentContext.mounted) {
                            ScaffoldMessenger.of(parentContext).showSnackBar(
                              const SnackBar(
                                content: Text(
                                    'شكراً لك! تم إرسال تقييم المندوب بنجاح'),
                              ),
                            );
                          }
                        } catch (e) {
                          if (dialogContext.mounted) {
                            setDialogState(() => isSubmitting = false);
                          }
                          if (parentContext.mounted) {
                            ScaffoldMessenger.of(parentContext).showSnackBar(
                              SnackBar(
                                content: Text(e
                                    .toString()
                                    .replaceAll('Exception: ', '')),
                                backgroundColor: Colors.redAccent,
                              ),
                            );
                          }
                        }
                      },
                child: isSubmitting
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: Colors.black),
                      )
                    : const Text('إرسال التقييم',
                        style: TextStyle(
                            color: Colors.black, fontWeight: FontWeight.bold)),
              ),
            ],
          ),
        ),
      ),
    ).whenComplete(() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        reviewController.dispose();
      });
    });
  }

  String _cleanAddressForCustomer(Map order) {
    final rawAddr = order['address']?.toString().trim() ?? '';
    if (rawAddr.isEmpty) return 'تعز';
    final cleaned = rawAddr
        .replaceAll(RegExp(r'\(الإحداثيات:.*?\)'), '')
        .replaceAll(RegExp(r'\(\s*[+-]?\d+(?:\.\d+)?\s*,\s*[+-]?\d+(?:\.\d+)?\s*\)'), '')
        .replaceAll(RegExp(r'\s+-\s*$'), '')
        .trim();
    return cleaned.isNotEmpty ? cleaned : 'تعز';
  }

  String _stageNarrative(String rawStatus, int currentStep) {
    switch (rawStatus.trim()) {
      case 'waitingForPricing':
      case 'waiting_for_pricing':
        return 'طلبك قيد المراجعة والتجهيز الأولي بكل عناية.';
      case 'pricingSentToCustomer':
      case 'pricing_sent_to_customer':
        return 'تم إعداد تسعيرة الطلب، يرجى مراجعة التفاصيل أدناه.';
      case 'waitingCourierApproval':
      case 'waiting_courier_approval':
      case 'approvedByCustomer':
        return 'تم اعتماد طلبك وجارٍ تنسيق تجهيزه وإرساله.';
      case 'finalPricingSentToCustomer':
      case 'final_pricing_sent_to_customer':
        return 'تم احتساب التسعيرة النهائية، بانتظار اعتمادك للمتابعة.';
      case 'acceptedByCourier':
      case 'accepted':
      case 'assigned':
        return 'تم تأكيد الطلب وبدأت مرحلة التجهيز والانطلاق.';
      case 'onTheWay':
      case 'on_the_way':
        return 'طلبك الآن في طريقه إليك وفق خط سير التوصيل.';
      case 'arrivedToCustomer':
      case 'arrived':
        return 'وصل الطلب إلى وجهتك، يرجى الاستلام.';
      case 'delivered':
        return 'اكتمل تسليم طلبك بنجاح، نسعد بخدمتك دائماً.';
      default:
        return currentStep >= 4
            ? 'اكتمل تسليم طلبك بنجاح.'
            : 'طلبك قيد المتابعة المستمرة.';
    }
  }

  /// شاشة كلاسيكية إبداعية مخصصة للعميل فقط (بدون موقع حي أو خريطة)
  Widget _buildCustomerClassicAtelierCard(
    BuildContext context,
    AppState appState,
    String rawStatus,
    int currentStep,
    Map order,
    String orderId,
  ) {
    final progressRatio = (currentStep / 4).clamp(0.0, 1.0);
    final bool isFinalPricingPending =
        rawStatus == 'finalPricingSentToCustomer' ||
            rawStatus == 'final_pricing_sent_to_customer';
    final bool isDelivered = rawStatus == 'delivered';
    final String statusLabel = isFinalPricingPending
        ? 'بانتظار موافقتك النهائية على التسعير'
        : appState.getArabicStatus(rawStatus);
    final String cleanAddress = _cleanAddressForCustomer(order);
    final String narrativeText = _stageNarrative(rawStatus, currentStep);
    final String displayCode = _formatTrackingOrderCode(orderId, false);

    final milestones = [
      ('استلام وتأسيس الطلب', 'تم تسجيل طلبك وحفظ بياناته', currentStep >= 0),
      ('مراجعة التسعيرة', 'تحديد وتأكيد تكلفة المنتجات', currentStep >= 1),
      ('تجهيز وانطلاق الطلب', 'إعداد الطلب وبدء مسار التوصيل', currentStep >= 2),
      ('الوصول إلى العنوان', 'بلوغ نقطة التسليم المتفق عليها', currentStep >= 3),
      ('إتمام التسليم', 'استلام الطلب بنجاح واكتمال الخدمة', currentStep >= 4),
    ];

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topRight,
          end: Alignment.bottomLeft,
          colors: [
            Color(0xFF231F18),
            Color(0xFF191919),
            Color(0xFF141414),
          ],
        ),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: Colors.amber.withOpacity(0.45), width: 1.2),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.45),
            blurRadius: 18,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // شارة كلاسيكية عليا
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: Colors.amber.withOpacity(0.14),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: Colors.amber.withOpacity(0.4)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.auto_awesome,
                          color: Colors.amber, size: 13),
                      const SizedBox(width: 5),
                      Text(
                        displayCode.isNotEmpty
                            ? 'بطاقة متابعة الطلب $displayCode'
                            : 'بطاقة متابعة الطلب',
                        style: const TextStyle(
                          color: Colors.amber,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
                Text(
                  '${(progressRatio * 100).round()}%',
                  style: const TextStyle(
                    color: Colors.amber,
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),

            // أيقونة كلاسيكية مزخرفة بالحالة الحالية
            Center(
              child: AnimatedBuilder(
                animation: _pulseController,
                builder: (context, child) {
                  final scale = isDelivered
                      ? 1.0
                      : 1.0 + (_pulseController.value * 0.05);
                  return Transform.scale(
                    scale: scale,
                    child: Container(
                      width: 78,
                      height: 78,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: RadialGradient(
                          colors: [
                            Colors.amber.withOpacity(0.28),
                            Colors.amber.withOpacity(0.05),
                          ],
                        ),
                        border: Border.all(
                          color: isDelivered
                              ? Colors.greenAccent.withOpacity(0.7)
                              : Colors.amber.withOpacity(0.75),
                          width: 1.6,
                        ),
                      ),
                      child: Icon(
                        isDelivered
                            ? Icons.workspace_premium_rounded
                            : (isFinalPricingPending
                                ? Icons.receipt_long_rounded
                                : Icons.local_mall_rounded),
                        color: isDelivered ? Colors.greenAccent : Colors.amber,
                        size: 36,
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 14),

            Center(
              child: Text(
                statusLabel,
                style: const TextStyle(
                  color: Colors.amber,
                  fontSize: 17,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 0.2,
                ),
                textAlign: TextAlign.center,
              ),
            ),
            const SizedBox(height: 6),
            Center(
              child: Text(
                narrativeText,
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 12.5,
                  height: 1.5,
                ),
                textAlign: TextAlign.center,
              ),
            ),

            const SizedBox(height: 18),

            // شريط تقدم كلاسيكي أنيق
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: LinearProgressIndicator(
                value: progressRatio,
                minHeight: 7,
                backgroundColor: Colors.white10,
                valueColor: AlwaysStoppedAnimation<Color>(
                  isDelivered ? Colors.greenAccent : Colors.amber,
                ),
              ),
            ),

            const SizedBox(height: 18),
            const Divider(color: Colors.white12, height: 1),
            const SizedBox(height: 14),

            // سجل المراحل الكلاسيكي للعميل
            ...List.generate(milestones.length, (idx) {
              final title = milestones[idx].$1;
              final subtitle = milestones[idx].$2;
              final done = milestones[idx].$3;
              final isActiveStage = idx == currentStep;
              final isLast = idx == milestones.length - 1;

              return IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 26,
                      child: Column(
                        children: [
                          Container(
                            width: 16,
                            height: 16,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: done
                                  ? (isActiveStage
                                      ? Colors.amber
                                      : Colors.amber.withOpacity(0.75))
                                  : Colors.transparent,
                              border: Border.all(
                                color: done ? Colors.amber : Colors.white24,
                                width: 1.8,
                              ),
                            ),
                            child: done
                                ? const Icon(Icons.check,
                                    size: 10, color: Colors.black)
                                : null,
                          ),
                          if (!isLast)
                            Expanded(
                              child: Container(
                                width: 1.5,
                                margin: const EdgeInsets.symmetric(vertical: 3),
                                color: done
                                    ? Colors.amber.withOpacity(0.45)
                                    : Colors.white12,
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Padding(
                        padding: EdgeInsets.only(bottom: isLast ? 2 : 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              title,
                              style: TextStyle(
                                color: isActiveStage
                                    ? Colors.amber
                                    : (done ? Colors.white : Colors.white38),
                                fontSize: 12.5,
                                fontWeight: isActiveStage
                                    ? FontWeight.bold
                                    : FontWeight.w500,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              subtitle,
                              style: TextStyle(
                                color:
                                    done ? Colors.white54 : Colors.white24,
                                fontSize: 11,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              );
            }),

            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              decoration: BoxDecoration(
                color: Colors.black.withOpacity(0.35),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.amber.withOpacity(0.18)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.location_city_rounded,
                      color: Colors.amber, size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'وجهة الطلب: $cleanAddress',
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  int _stepFromStatus(String rawStatus) {
    switch (rawStatus.trim()) {
      case 'waitingForPricing':
      case 'waiting_for_pricing':
        return 0;
      case 'pricingSentToCustomer':
      case 'pricing_sent_to_customer':
      case 'waitingCourierApproval':
      case 'waiting_courier_approval':
      case 'approvedByCustomer':
      case 'finalPricingSentToCustomer':
      case 'final_pricing_sent_to_customer':
        return 1;
      case 'acceptedByCourier':
      case 'accepted':
      case 'assigned':
      case 'onTheWay':
      case 'on_the_way':
        return 2;
      case 'arrivedToCustomer':
      case 'arrived':
        return 3;
      case 'delivered':
        return 4;
      default:
        return 0;
    }
  }

  double _computeGrandTotal(
      Map order, double finalProductsPrice, double deliveryFee) {
    final double sumTotal = finalProductsPrice + deliveryFee;
    final double dbTotalAmount = double.tryParse(
            order['total_amount']?.toString() ??
                order['total']?.toString() ??
                '0') ??
        0.0;
    final double dbTotalPrice =
        double.tryParse(order['total_price']?.toString() ?? '0') ?? 0.0;
    if (sumTotal > 0 && (dbTotalAmount < sumTotal || dbTotalPrice < sumTotal)) {
      return sumTotal;
    }
    if (dbTotalAmount > 0) return dbTotalAmount;
    if (dbTotalPrice > 0) return dbTotalPrice;
    return sumTotal;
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

  String _sectionBadgeLabel(String kind, String title) {
    if (title.trim().isNotEmpty) return title.trim();
    switch (kind) {
      case 'sweets':
        return 'قسم الحلويات';
      case 'restaurant':
        return 'المطعم';
      default:
        return 'القسم / المتجر';
    }
  }

  List<_OrderSectionGroup> _parseOrderSections(Map order) {
    final raw = (order['items_description'] ??
            order['items_desc'] ??
            order['itemsDesc'] ??
            '')
        .toString()
        .trim();
    if (raw.isEmpty) return const [];

    final String primaryPart = raw.split(' — ').first.trim();
    final List<String> tokens = primaryPart
        .split(RegExp(r'\s*/\s*|\n+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();

    final Map<String, List<_OrderLineItem>> grouped = {};
    final Map<String, String> kindsBySection = {};
    final List<String> sectionOrder = [];

    for (var token in tokens) {
      String sectionName = 'الأصناف المطلوبة';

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
        working = working
            .replaceRange(lastPrice.start, lastPrice.end, '')
            .trim();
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
        _OrderLineItem(
          name: working,
          quantityText: qtyText,
          priceText: priceText,
        ),
      );
    }

    return sectionOrder
        .map(
          (sec) => _OrderSectionGroup(
            sectionTitle: _sectionBadgeLabel(kindsBySection[sec] ?? 'store', sec),
            sectionKind: kindsBySection[sec] ?? 'store',
            items: grouped[sec] ?? const [],
          ),
        )
        .where((g) => g.items.isNotEmpty)
        .toList();
  }

  Widget _buildStructuredItemsView(Map order) {
    final sections = _parseOrderSections(order);
    if (sections.isEmpty) {
      return const Text(
        'غير متوفرة',
        style: TextStyle(color: Colors.white70, fontSize: 13),
      );
    }

    int serialCounter = 1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: sections.map((group) {
        final badgeColor = group.sectionKind == 'restaurant'
            ? Colors.orangeAccent
            : (group.sectionKind == 'sweets'
                ? Colors.pinkAccent
                : Colors.amber);

        return Container(
          width: double.infinity,
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: Colors.black.withOpacity(0.25),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: badgeColor.withOpacity(0.35)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(_sectionIcon(group.sectionKind),
                      color: badgeColor, size: 16),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      group.sectionTitle,
                      style: TextStyle(
                        color: badgeColor,
                        fontWeight: FontWeight.bold,
                        fontSize: 12.5,
                      ),
                    ),
                  ),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: badgeColor.withOpacity(0.14),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '${group.items.length} صنف',
                      style: TextStyle(
                        color: badgeColor,
                        fontSize: 10.5,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ...group.items.map((item) {
                final currentSerial = serialCounter++;
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Container(
                        width: 22,
                        height: 22,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: Colors.amber.withOpacity(0.16),
                          borderRadius: BorderRadius.circular(6),
                          border:
                              Border.all(color: Colors.amber.withOpacity(0.4)),
                        ),
                        child: Text(
                          '$currentSerial',
                          style: const TextStyle(
                            color: Colors.amber,
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          item.name,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: Colors.white10,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          'الكمية: ${item.quantityText}',
                          style: const TextStyle(
                            color: Colors.amberAccent,
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                          ),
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
                            fontWeight: FontWeight.w600,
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
      }).toList(),
    );
  }

  @override
  void dispose() {
    _pulseController.dispose();
    _locationPollTimer?.cancel();
    if (_orderChannel != null) {
      unawaited(Supabase.instance.client.removeChannel(_orderChannel!));
    }
    if (_locationChannel != null) {
      unawaited(Supabase.instance.client.removeChannel(_locationChannel!));
    }
    _mapController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final appState = Provider.of<AppState>(context);
    final String targetId = _resolveTargetOrderId();
    final order = appState.orders.firstWhere(
      (o) => o['id'].toString().trim() == targetId,
      orElse: () => _fetchedOrderFallback ?? widget.orderMap ?? {},
    );

    if (order.isEmpty && _isFetchingOrder) {
      return Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          backgroundColor: const Color(0xFF121212),
          appBar: AppBar(
            backgroundColor: const Color(0xFF1E1E1E),
            title:
                const Text('تتبع الطلب', style: TextStyle(color: Colors.amber)),
            iconTheme: const IconThemeData(color: Colors.amber),
          ),
          body: const Center(
            child: CircularProgressIndicator(color: Colors.amber),
          ),
        ),
      );
    }

    if (order.isEmpty) {
      return Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          backgroundColor: const Color(0xFF121212),
          appBar: AppBar(
            backgroundColor: const Color(0xFF1E1E1E),
            title:
                const Text('تتبع الطلب', style: TextStyle(color: Colors.amber)),
            iconTheme: const IconThemeData(color: Colors.amber),
          ),
          body: const Center(
            child: Text('عذراً، لم يتم العثور على تفاصيل هذا الطلب',
                style: TextStyle(color: Colors.grey)),
          ),
        ),
      );
    }

    final String rawStatus =
        order['status']?.toString().trim() ?? 'waitingForPricing';
    final int currentStep = _stepFromStatus(rawStatus);
    final steps = [
      {'title': 'التأسيس', 'icon': Icons.receipt_long},
      {'title': 'التسعير', 'icon': Icons.local_offer},
      {'title': 'في الطريق', 'icon': Icons.two_wheeler},
      {'title': 'الوصول', 'icon': Icons.location_on},
      {'title': 'التسليم', 'icon': Icons.check_circle},
    ];
    final double deliveryFee = appState.getOrderDeliveryFee(order);
    final double finalProductsPrice = appState.getOrderProductsTotal(order);
    final double grandTotal =
        _computeGrandTotal(order, finalProductsPrice, deliveryFee);
    final String courierName =
        order['assigned_courier']?.toString() ?? 'مندوب عام';

    // الموقع الحي للمشرف والمندوب فقط؛ العميل يحصل على شاشة كلاسيكية إبداعية
    final bool isManagerOrCourier = _isPrivilegedUser(appState);
    final bool canShowLiveMap = isManagerOrCourier;
    final String headerOrderCode =
        _formatTrackingOrderCode(targetId, isManagerOrCourier);

    final bool isAdminInitialPricing = rawStatus == 'pricingSentToCustomer' ||
        rawStatus == 'pricing_sent_to_customer';
    final bool isFinalVariablePricing =
        rawStatus == 'finalPricingSentToCustomer' ||
            rawStatus == 'final_pricing_sent_to_customer';
    final String areaDisplay = _cleanAddressForCustomer(order);
    final String distanceToCourier = _formatDistanceToCourier();
    final double? restaurantRatingVal = _restaurantRatingData != null
        ? double.tryParse(_restaurantRatingData!['rating']?.toString() ?? '')
        : null;
    final String restaurantReviewVal =
        _restaurantRatingData?['comment']?.toString() ?? '';
    final double? courierRatingVal = _courierRatingData != null
        ? double.tryParse(_courierRatingData!['rating']?.toString() ?? '')
        : null;
    final String courierReviewVal =
        _courierRatingData?['comment']?.toString() ?? '';

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: const Color(0xFF121212),
        appBar: AppBar(
          backgroundColor: const Color(0xFF1E1E1E),
          elevation: 0,
          title: Text(
              headerOrderCode.isNotEmpty
                  ? 'تتبع الطلب $headerOrderCode'
                  : 'تتبع الطلب',
              style: const TextStyle(
                  color: Colors.amber,
                  fontWeight: FontWeight.bold,
                  fontSize: 16)),
          iconTheme: const IconThemeData(color: Colors.amber),
        ),
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(vertical: 14, horizontal: 8),
                decoration: BoxDecoration(
                  color: const Color(0xFF1E1E1E),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: Colors.amber.withOpacity(0.3)),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                  children: List.generate(steps.length, (index) {
                    bool isCompleted = index <= currentStep;
                    bool isCurrent = index == currentStep;
                    return Expanded(
                      child: Column(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: isCompleted ? Colors.amber : Colors.black45,
                              shape: BoxShape.circle,
                              border: Border.all(
                                  color: isCurrent
                                      ? Colors.white
                                      : Colors.transparent,
                                  width: 2),
                              boxShadow: isCurrent
                                  ? [
                                      BoxShadow(
                                          color: Colors.amber.withOpacity(0.6),
                                          blurRadius: 8)
                                    ]
                                  : [],
                            ),
                            child: Icon(
                              steps[index]['icon'] as IconData,
                              size: 16,
                              color: isCompleted ? Colors.black : Colors.grey,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            steps[index]['title'].toString(),
                            style: TextStyle(
                              color: isCurrent
                                  ? Colors.amber
                                  : (isCompleted
                                      ? Colors.white70
                                      : Colors.grey),
                              fontSize: 10,
                              fontWeight: isCurrent
                                  ? FontWeight.bold
                                  : FontWeight.normal,
                            ),
                            textAlign: TextAlign.center,
                          ),
                        ],
                      ),
                    );
                  }),
                ),
              ),
              const SizedBox(height: 16),
              if (canShowLiveMap) ...[
                Container(
                  height: 280,
                  decoration: BoxDecoration(
                    color: const Color(0xFF1E1E1E),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(
                        color: Colors.amber.withOpacity(0.4), width: 1.5),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Stack(
                    children: [
                      FlutterMap(
                        mapController: _mapController,
                        options: MapOptions(
                          initialCenter: _courierPosition ?? _customerPosition,
                          initialZoom: 16.0,
                          onPositionChanged: (camera, hasGesture) {
                            if (hasGesture && _followCourier) {
                              setState(() => _followCourier = false);
                            }
                          },
                        ),
                        children: [
                          TileLayer(
                            urlTemplate:
                                'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                            fallbackUrl:
                                'https://server.arcgisonline.com/ArcGIS/rest/services/World_Street_Map/MapServer/tile/{z}/{y}/{x}',
                            userAgentPackageName: 'com.fast.taiz',
                            tileProvider: NetworkTileProvider(),
                            maxZoom: 19,
                            errorTileCallback: (tile, error, stackTrace) {},
                          ),
                          if (_courierPosition != null)
                            PolylineLayer(
                              polylines: [
                                Polyline(
                                  points: [
                                    _courierPosition!,
                                    _customerPosition,
                                  ],
                                  color: Colors.amber.withOpacity(0.85),
                                  strokeWidth: 3.5,
                                ),
                              ],
                            ),
                          MarkerLayer(
                            markers: [
                              Marker(
                                point: _customerPosition,
                                width: 105,
                                height: 68,
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 6, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: Colors.redAccent,
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                      child: const Text(
                                        'موقع العميل',
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontSize: 10,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    ),
                                    const Icon(Icons.location_pin,
                                        color: Colors.redAccent, size: 40),
                                  ],
                                ),
                              ),
                              if (_courierPosition != null)
                                Marker(
                                  point: _courierPosition!,
                                  width: 110,
                                  height: 74,
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 7, vertical: 2),
                                        decoration: BoxDecoration(
                                          color: Colors.black87,
                                          borderRadius:
                                              BorderRadius.circular(8),
                                          border: Border.all(
                                              color: Colors.greenAccent),
                                        ),
                                        child: Text(
                                          courierName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            color: Colors.greenAccent,
                                            fontSize: 10,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Container(
                                        padding: const EdgeInsets.all(7),
                                        decoration: BoxDecoration(
                                          color: Colors.amber,
                                          shape: BoxShape.circle,
                                          boxShadow: [
                                            BoxShadow(
                                                color: Colors.black
                                                    .withOpacity(0.5),
                                                blurRadius: 8)
                                          ],
                                        ),
                                        child: const Icon(
                                            Icons.two_wheeler_rounded,
                                            color: Colors.black,
                                            size: 24),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                      Positioned(
                        top: 10,
                        right: 10,
                        left: 10,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 6),
                          decoration: BoxDecoration(
                            color: Colors.black.withOpacity(0.8),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                                color: Colors.amber.withOpacity(0.5)),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                _courierPosition != null
                                    ? Icons.gps_fixed
                                    : Icons.gps_not_fixed,
                                color: _courierPosition != null
                                    ? Colors.greenAccent
                                    : Colors.amber,
                                size: 15,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  _courierPosition != null
                                      ? (distanceToCourier.isNotEmpty
                                          ? 'تتبع حي ($courierName) • المسافة: $distanceToCourier'
                                          : 'تتبع حي للمندوب ($courierName) • $areaDisplay')
                                      : 'بانتظار إشارة موقع المندوب ($courierName) • $areaDisplay',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 11,
                                      fontWeight: FontWeight.bold),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      Positioned(
                        bottom: 10,
                        left: 10,
                        right: 10,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            if (_courierPosition != null) ...[
                              _buildMapOverlayChip(
                                icon: _followCourier
                                    ? Icons.my_location
                                    : Icons.location_searching,
                                label:
                                    _followCourier ? 'متابعة حية' : 'تتبع المندوب',
                                active: _followCourier,
                                onTap: () {
                                  setState(() {
                                    _followCourier = !_followCourier;
                                  });
                                  if (_followCourier &&
                                      _courierPosition != null) {
                                    safeMoveMapTo(_courierPosition!, 16.8);
                                  }
                                },
                              ),
                              const SizedBox(width: 6),
                              _buildMapOverlayChip(
                                icon: Icons.zoom_out_map_rounded,
                                label: 'إظهار الطرفين',
                                active: false,
                                onTap: () {
                                  setState(() => _followCourier = false);
                                  _fitCustomerAndCourierBounds();
                                },
                              ),
                              const SizedBox(width: 6),
                            ],
                            _buildMapOverlayChip(
                              icon: Icons.person_pin_circle,
                              label: 'موقع العميل',
                              active: false,
                              onTap: () {
                                setState(() => _followCourier = false);
                                safeMoveMapTo(_customerPosition, 16.5);
                              },
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
              ] else ...[
                CustomerCurvedOrderTrackingCard(
                  orderId: targetId,
                  status: rawStatus,
                  courierId: order['courier_id']?.toString(),
                  courierName: courierName,
                  isRated: courierRatingVal != null ||
                      appState.ratedCourierOrderIds
                          .contains(int.tryParse(targetId) ?? -1),
                  existingRating: courierRatingVal?.round() ??
                      appState.ratedCourierOrderStars[
                          int.tryParse(targetId) ?? -1],
                  onSubmitRating: (stars, comment, tags) async {
                    final combinedComment = [
                      if (tags.isNotEmpty) tags.join(' • '),
                      if (comment.trim().isNotEmpty) comment.trim(),
                    ].join(' — ');
                    await appState.submitCourierRating(
                      orderId: targetId,
                      courierName:
                          courierName.isEmpty ? 'مندوب عام' : courierName,
                      rating: stars.toDouble(),
                      reviewText: combinedComment,
                    );
                    await _fetchOrderRatings(targetId);
                    if (mounted) {
                      setState(() {});
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text(
                              'شكراً لك! تم إرسال تقييمك للمندوب بنجاح ⭐'),
                          backgroundColor: Colors.green,
                        ),
                      );
                    }
                  },
                ),
                const SizedBox(height: 16),
              ],
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: const Color(0xFF1E1E1E),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: Colors.amber.withOpacity(0.2)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('تفاصيل الطلب والأسعار',
                        style: TextStyle(
                            color: Colors.amber,
                            fontWeight: FontWeight.bold,
                            fontSize: 14)),
                    const Divider(color: Colors.white12, height: 16),
                    _buildStructuredItemsView(order),
                    const SizedBox(height: 8),
                    Text('العنوان: $areaDisplay',
                        style:
                            const TextStyle(color: Colors.grey, fontSize: 12)),
                    const SizedBox(height: 6),
                    Text(
                      'وقت الطلب: ${OrderTimeHelper.formatDateTime(order['created_at'])}',
                      style:
                          const TextStyle(color: Colors.grey, fontSize: 12),
                    ),
                    const SizedBox(height: 12),
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.black26,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'سعر المنتجات: ${finalProductsPrice.toStringAsFixed(0)} ر.ي',
                            style: const TextStyle(
                                color: Colors.white70, fontSize: 13),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'رسوم التوصيل: ${deliveryFee.toStringAsFixed(0)} ر.ي',
                            style: const TextStyle(
                                color: Colors.amber,
                                fontSize: 13,
                                fontWeight: FontWeight.bold),
                          ),
                          const Divider(color: Colors.white12, height: 8),
                          Text(
                            'الإجمالي الكلي: ${grandTotal.toStringAsFixed(0)} ر.ي',
                            style: const TextStyle(
                                color: Colors.greenAccent,
                                fontWeight: FontWeight.bold,
                                fontSize: 14),
                          ),
                        ],
                      ),
                    ),
                    if (!isManagerOrCourier &&
                        (isAdminInitialPricing || isFinalVariablePricing)) ...[
                      const SizedBox(height: 14),
                      if (isFinalVariablePricing)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Text(
                            'تم تسعير المنتجات المتغيرة (${finalProductsPrice.toStringAsFixed(0)} ر.ي). هل توافق على الإجمالي الكلي (${grandTotal.toStringAsFixed(0)} ر.ي) لمتابعة الطلب؟',
                            style: const TextStyle(
                                color: Colors.amber,
                                fontSize: 12,
                                fontWeight: FontWeight.bold),
                          ),
                        ),
                      Row(
                        children: [
                          Expanded(
                            child: ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: Colors.green,
                                foregroundColor: Colors.white,
                                padding:
                                    const EdgeInsets.symmetric(vertical: 12),
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12)),
                              ),
                              onPressed: _isSubmittingOrderAction
                                  ? null
                                  : () => _handleCustomerPricingDecision(
                                        context,
                                        appState,
                                        targetId,
                                        approve: true,
                                        isFinalVariablePricing:
                                            isFinalVariablePricing,
                                      ),
                              icon: _isSubmittingOrderAction
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 2, color: Colors.white))
                                  : const Icon(Icons.check_circle, size: 18),
                              label: Text(
                                _isSubmittingOrderAction
                                    ? 'جاري التأكيد...'
                                    : (isFinalVariablePricing
                                        ? 'موافقة ومتابعة الطلب'
                                        : 'تأكيد السعر والموافقة'),
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold, fontSize: 12),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                side: const BorderSide(color: Colors.redAccent),
                                foregroundColor: Colors.redAccent,
                                padding:
                                    const EdgeInsets.symmetric(vertical: 12),
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12)),
                              ),
                              onPressed: _isSubmittingOrderAction
                                  ? null
                                  : () => _handleCustomerPricingDecision(
                                        context,
                                        appState,
                                        targetId,
                                        approve: false,
                                      ),
                              icon: const Icon(Icons.cancel, size: 18),
                              label: const Text(
                                'إلغاء الطلب',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold, fontSize: 12),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 16),
              if (rawStatus == 'delivered') ...[
                if (_isLoadingRatings)
                  const Center(
                    child: Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: CircularProgressIndicator(color: Colors.amber),
                    ),
                  )
                else if (!isManagerOrCourier) ...[
                  Row(
                    children: [
                      Expanded(
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: _restaurantRatingData != null
                                ? Colors.grey[800]
                                : Colors.amber,
                            foregroundColor: _restaurantRatingData != null
                                ? Colors.white
                                : Colors.black,
                            minimumSize: const Size(double.infinity, 48),
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12)),
                          ),
                          icon: Icon(
                              _restaurantRatingData != null
                                  ? Icons.check
                                  : Icons.store,
                              size: 18),
                          label: Text(
                              _restaurantRatingData != null
                                  ? 'تم تقييم المطعم'
                                  : 'تقييم المطعم',
                              style: const TextStyle(
                                  fontWeight: FontWeight.bold, fontSize: 12)),
                          onPressed: _restaurantRatingData != null
                              ? null
                              : () => _showRestaurantRatingDialog(
                                  context, appState, targetId),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: _courierRatingData != null
                                ? Colors.grey[800]
                                : Colors.amber,
                            foregroundColor: _courierRatingData != null
                                ? Colors.white
                                : Colors.black,
                            minimumSize: const Size(double.infinity, 48),
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12)),
                          ),
                          icon: Icon(
                              _courierRatingData != null
                                  ? Icons.check
                                  : Icons.two_wheeler,
                              size: 18),
                          label: Text(
                              _courierRatingData != null
                                  ? 'تم تقييم المندوب'
                                  : 'تقييم المندوب',
                              style: const TextStyle(
                                  fontWeight: FontWeight.bold, fontSize: 12)),
                          onPressed: _courierRatingData != null
                              ? null
                              : () => _showCourierRatingDialog(
                                  context, appState, targetId, courierName),
                        ),
                      ),
                    ],
                  ),
                ] else ...[
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1E1E1E),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: Colors.amber.withOpacity(0.3)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('تقييمات العميل لهذا الطلب:',
                            style: TextStyle(
                                color: Colors.amber,
                                fontWeight: FontWeight.bold,
                                fontSize: 14)),
                        const SizedBox(height: 10),
                        Text(
                            'تقييم المطعم: ${restaurantRatingVal != null ? "$restaurantRatingVal / 5" : "لم يُقيم بعد"}',
                            style: const TextStyle(
                                color: Colors.white, fontSize: 13)),
                        if (restaurantReviewVal.isNotEmpty)
                          Text('ملاحظة المطعم: "$restaurantReviewVal"',
                              style: const TextStyle(
                                  color: Colors.white70, fontSize: 12)),
                        const Divider(color: Colors.white12),
                        Text(
                            'تقييم المندوب: ${courierRatingVal != null ? "$courierRatingVal / 5" : "لم يُقيم بعد"}',
                            style: const TextStyle(
                                color: Colors.white, fontSize: 13)),
                        if (courierReviewVal.isNotEmpty)
                          Text('ملاحظة المندوب: "$courierReviewVal"',
                              style: const TextStyle(
                                  color: Colors.white70, fontSize: 12)),
                      ],
                    ),
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMapOverlayChip({
    required IconData icon,
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
        decoration: BoxDecoration(
          color: active ? Colors.amber : Colors.black.withOpacity(0.82),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: active ? Colors.amber : Colors.amber.withOpacity(0.45),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 14,
              color: active ? Colors.black : Colors.amber,
            ),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                color: active ? Colors.black : Colors.white,
                fontSize: 10.5,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
